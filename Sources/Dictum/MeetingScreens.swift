import AppKit
import ScreenCaptureKit
import Vision

/// One screenshot of a screen shared in a meeting, saved next to the transcript.
struct MeetingScreen: Codable, Equatable, Identifiable {
    var id: String { file }
    /// Image file name inside the meeting's `.screens` folder, "s003_12-34.jpg".
    var file: String
    /// Transcript clock of the moment the screen settled, "12:34".
    var time: String
    /// Seconds since the recording started, the same timeline as the transcript lines.
    var t: Double
    /// Text read from the screenshot (Vision), for the summary, the search and MCP.
    var ocrText: String
    /// "teams" (the call window, a screen someone else shares), "display" (the user's own shared screen) or "zoom".
    var source: String
}

/// Storage of the shared-screen screenshots: `<meeting>.screens/` beside the transcript, with `screens.json` and the
/// JPEG files.
/// - The folder ends in ".screens", which keeps it out of the meeting folders (`AppModel.refreshFolders`).
/// - It is one of the meeting's companion files, so it is trashed, moved and merged with the meeting.
enum MeetingScreens {
    static let suffix = "screens"

    nonisolated static func folder(for transcript: URL) -> URL {
        transcript.deletingPathExtension().appendingPathExtension(suffix)
    }

    nonisolated static func listURL(for transcript: URL) -> URL {
        folder(for: transcript).appendingPathComponent("screens.json")
    }

    /// Whether a directory in the meetings root holds screenshots, not meetings.
    nonisolated static func isScreensFolder(_ name: String) -> Bool {
        name.lowercased().hasSuffix("." + suffix)
    }

    /// Only plain names inside the folder: no path, no "..", ASCII letters, digits, "_", "-", ".".
    nonisolated static func isSafe(_ file: String) -> Bool {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-.")
        return !file.isEmpty && !file.hasPrefix(".") && !file.contains("..")
            && file.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    nonisolated static func imageURL(_ screen: MeetingScreen, for transcript: URL) -> URL {
        folder(for: transcript).appendingPathComponent(screen.file)
    }

    /// Small copy shown in the transcript, "s003_12-34.thumb.jpg"; the full picture opens on a click.
    nonisolated static func thumbnailName(_ file: String) -> String {
        (file as NSString).deletingPathExtension + ".thumb.jpg"
    }

    /// The small copy when there is one, else the full picture.
    nonisolated static func thumbnailURL(_ screen: MeetingScreen, for transcript: URL) -> URL {
        let thumb = folder(for: transcript).appendingPathComponent(thumbnailName(screen.file))
        return FileManager.default.fileExists(atPath: thumb.path) ? thumb : imageURL(screen, for: transcript)
    }

    /// The picture scaled to `width` (never up).
    nonisolated static func scaled(_ image: CGImage, width: Int) -> CGImage? {
        guard image.width > width else { return image }
        let height = max(1, image.height * width / image.width)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    /// The meeting's screenshots in time order; entries with an unsafe name or a missing file are left out.
    nonisolated static func load(for transcript: URL) -> [MeetingScreen] {
        guard let data = try? Data(contentsOf: listURL(for: transcript)),
              let list = try? JSONDecoder().decode([MeetingScreen].self, from: data) else { return [] }
        let fm = FileManager.default
        return list
            .filter { isSafe($0.file) && fm.fileExists(atPath: imageURL($0, for: transcript).path) }
            .sorted { $0.t < $1.t }
    }

    nonisolated static func save(_ list: [MeetingScreen], for transcript: URL) throws {
        try FileManager.default.createDirectory(at: folder(for: transcript), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(list.sorted { $0.t < $1.t }).write(to: listURL(for: transcript), options: .atomic)
    }

    /// File name of the next screenshot: numbered after the highest number used, with its clock.
    nonisolated static func fileName(number: Int, t: Double) -> String {
        String(format: "s%03d_", number) + VideoTime.fileStamp(t) + ".jpg"
    }

    nonisolated static func nextNumber(_ list: [MeetingScreen]) -> Int {
        let used = list.compactMap { screen -> Int? in
            guard screen.file.hasPrefix("s") else { return nil }
            return Int(screen.file.dropFirst().prefix { $0.isNumber })
        }
        return (used.max() ?? 0) + 1
    }

    /// Where each screenshot goes among the transcript lines: before the first line that starts at or after it
    /// (key = that line's position in `entries`), or after the last line (key = `entries.count`).
    nonisolated static func slots(_ screens: [MeetingScreen], entries: [AppModel.TranscriptEntry]) -> [Int: [MeetingScreen]] {
        guard !screens.isEmpty else { return [:] }
        let times = entries.map { MeetingMerge.seconds(fromClock: $0.time) }
        var result: [Int: [MeetingScreen]] = [:]
        for screen in screens.sorted(by: { $0.t < $1.t }) {
            let slot = times.firstIndex { $0 >= screen.t } ?? entries.count
            result[slot, default: []].append(screen)
        }
        return result
    }

    /// Moves one screenshot to the Trash and drops it from the list. The folder goes too when it was the last.
    nonisolated static func remove(_ screen: MeetingScreen, for transcript: URL) throws {
        let fm = FileManager.default
        let image = imageURL(screen, for: transcript)
        if fm.fileExists(atPath: image.path) { try fm.trashItem(at: image, resultingItemURL: nil) }
        let thumb = folder(for: transcript).appendingPathComponent(thumbnailName(screen.file))
        if fm.fileExists(atPath: thumb.path) { try? fm.trashItem(at: thumb, resultingItemURL: nil) }
        let rest = load(for: transcript).filter { $0.file != screen.file }
        if rest.isEmpty {
            try? fm.trashItem(at: folder(for: transcript), resultingItemURL: nil)
        } else {
            try save(rest, for: transcript)
        }
    }

    /// Text of the screenshots for the summary: "[mm:ss] line · line", at most `limit` characters. Each screen is
    /// shortened first; when they still do not fit, every n-th one across the meeting.
    nonisolated static func summaryText(_ list: [MeetingScreen], limit: Int = 3_000) -> String {
        let items = list.compactMap { screen -> String? in
            let lines = screen.ocrText.split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.count >= 2 }
            guard !lines.isEmpty else { return nil }
            return "[\(screen.time)] " + lines.joined(separator: " · ")
        }
        guard !items.isEmpty else { return "" }
        let each = max(120, limit / items.count)
        let short = items.map { $0.count > each ? String($0.prefix(each)) + "…" : $0 }
        var chosen = short
        var step = 1
        while chosen.joined(separator: "\n").count > limit, step < short.count {
            step += 1
            chosen = short.enumerated().filter { $0.offset % step == 0 }.map(\.element)
        }
        return chosen.joined(separator: "\n")
    }

    /// Screenshots of merged meeting parts, gathered into the first part's folder with their times moved by the
    /// part's offset on the merged timeline. The images are copied: the later parts' folders go to the Trash with
    /// their transcripts, where they can still be restored.
    nonisolated static func merge(parts: [(transcript: URL, offset: Double)], into first: URL) throws {
        let fm = FileManager.default
        // The first part starts the merged timeline (offset 0), so its own screens keep their times.
        var merged = load(for: first)
        var number = nextNumber(merged)
        var added = false
        for part in parts where part.transcript != first {
            for screen in load(for: part.transcript) {
                let t = screen.t + part.offset
                let name = fileName(number: number, t: t)
                number += 1
                try fm.createDirectory(at: folder(for: first), withIntermediateDirectories: true)
                try fm.copyItem(at: imageURL(screen, for: part.transcript), to: folder(for: first).appendingPathComponent(name))
                let thumb = folder(for: part.transcript).appendingPathComponent(thumbnailName(screen.file))
                if fm.fileExists(atPath: thumb.path) {
                    try? fm.copyItem(at: thumb, to: folder(for: first).appendingPathComponent(thumbnailName(name)))
                }
                merged.append(MeetingScreen(file: name, time: VideoTime.clock(t), t: t, ocrText: screen.ocrText, source: screen.source))
                added = true
            }
        }
        if added { try save(merged, for: first) }
    }
}

/// Decides when a sampled screen is worth a screenshot. Pure, for the self test.
/// - A screen counts once it holds still for `holdSamples` samples in a row (about 4 s at one sample per 2 s):
///   a slide, a document or a demo paused on a view, not the motion of video tiles or of scrolling.
/// - Not again when it looks like one already saved or already turned down (difference hash, as for video slides).
/// - It must carry text that is not just the participants' names (`isContent`): a gallery of faces or of name
///   tiles is no shared screen.
enum ScreenPick {
    static let width = VideoAnalysis.signatureWidth, height = VideoAnalysis.signatureHeight
    /// Mean pixel difference (0–255) under which two samples are the same screen. A little above the video value
    /// (2.5): window captures are full range and carry the speaker frames and the cursor-free chrome.
    static let still: Double = 3.0
    static let holdSamples = 2
    static let differentBits = VideoAnalysis.differentBits

    /// 64×36 grey thumbnail of a captured image.
    static func signature(of image: CGImage) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: width * height)
        pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return pixels
    }

    struct Tracker {
        private var last: [UInt8]?
        private var stillCount = 0
        /// Hash of the still screen judged last: a screen that drifts slowly to other content (a scroll at under
        /// the motion threshold per sample) is judged again once it no longer looks like it.
        private var anchor: [UInt64]?
        private(set) var saved: [[UInt64]] = []
        private(set) var turnedDown: [[UInt64]] = []

        /// True when the screen holds still on something not judged just now, not saved and not turned down.
        mutating func feed(_ signature: [UInt8]) -> Bool {
            defer { last = signature }
            guard let previous = last, previous.count == signature.count else {
                stillCount = 0
                anchor = nil
                return false
            }
            guard VideoAnalysis.meanAbsoluteDifference(signature, previous) < still else {
                stillCount = 0
                anchor = nil
                return false
            }
            stillCount += 1
            guard stillCount >= holdSamples else { return false }
            let hash = VideoAnalysis.differenceHash(signature, width: width, height: height)
            if let anchor, VideoAnalysis.hammingDistance(anchor, hash) < differentBits { return false }
            anchor = hash
            let known = saved + turnedDown
            return !known.contains { VideoAnalysis.hammingDistance($0, hash) < differentBits }
        }

        /// The screen just judged was not looked at after all (too soon after the last screenshot, the capture
        /// failed): judge it again at the next still sample.
        mutating func rearm() {
            anchor = nil
        }

        mutating func accept(_ signature: [UInt8]) {
            saved.append(VideoAnalysis.differenceHash(signature, width: width, height: height))
        }

        /// A screen without content (faces, names); kept so it is not read again when the view comes back.
        mutating func turnDown(_ signature: [UInt8]) {
            turnedDown.append(VideoAnalysis.differenceHash(signature, width: width, height: height))
            if turnedDown.count > 60 { turnedDown.removeFirst() }
        }
    }

    /// Words of the read text, folded, of 2+ letters.
    static func words(_ text: String) -> [String] {
        MeetingSearch.words(text).filter { $0.count >= 2 }
    }

    /// Words of the call's own interface and of tile labels, never content.
    static let interfaceWords: Set<String> = [
        "muted", "unmuted", "mute", "unmute", "camera", "video", "audio", "mic", "microphone", "guest", "host",
        "organizer", "presenter", "presenting", "sharing", "share", "screen", "raise", "hand", "chat", "people",
        "more", "leave", "join", "react", "view", "apps", "rooms", "record", "recording", "transcript", "live",
        "external", "is", "on", "off", "you", "me", "the", "and", "speaking", "ztlumeno", "ztlumit", "kamera",
        "mikrofon", "hoste", "sdileni", "sdilet", "obrazovka", "prezentuje", "zvednuta", "ruka", "opustit",
        "pripojit", "zobrazeni", "nahravani", "prepis", "ja", "mluvi"
    ]

    /// Whether the read text makes a shared screen: at least 12 words that are not names of people in the call or
    /// interface words, in at least 2 lines of 3 or more such words. A gallery shows only names and tile labels.
    static func isContent(_ text: String, names: [String]) -> Bool {
        let nameWords = Set(names.flatMap { words($0) })
        func meaningful(_ line: Substring) -> [String] {
            words(String(line)).filter { !nameWords.contains($0) && !interfaceWords.contains($0) }
        }
        let lines = text.split(separator: "\n").map(meaningful)
        let total = lines.reduce(0) { $0 + $1.count }
        let fullLines = lines.filter { $0.count >= 3 }.count
        return total >= 12 && fullLines >= 2
    }

    /// Share of words two texts have in common (Jaccard, words of 3+ letters): a chat or a document that only
    /// scrolled a little reads nearly the same as the screenshot before it.
    static func similarity(_ a: String, _ b: String) -> Double {
        let x = Set(words(a).filter { $0.count >= 3 }), y = Set(words(b).filter { $0.count >= 3 })
        guard !x.isEmpty || !y.isEmpty else { return 1 }
        return Double(x.intersection(y).count) / Double(x.union(y).count)
    }

    /// Text that differs this little from the last screenshot is the same screen.
    static let sameText = 0.8

    /// The window to capture.
    /// - Teams: only a window Dictum confirmed as the call (`TeamsDetector.callFrames`, matched by frame), never a
    ///   popped-out chat with the same title, never the main window.
    /// - Nothing while the user shares their own screen (Teams shows its sharing bar): what is shared is theirs,
    ///   and Teams does not say whether it is one window or the whole display with mail and notifications.
    /// - Zoom: its meeting window.
    enum Target: Equatable {
        case window(index: Int)
        case none
    }

    static func target(windows: [(title: String, frame: CGRect, teams: Bool, zoom: Bool)], callFrames: [CGRect]) -> Target {
        if windows.contains(where: { window in
            window.teams && TeamsDetector.classify(window.title) == .sharingBar
                && !TeamsDetector.compactPrefixes.contains { window.title.lowercased().hasPrefix($0) }
        }) {
            return .none
        }
        func near(_ a: CGRect, _ b: CGRect) -> Bool {
            abs(a.minX - b.minX) <= 8 && abs(a.minY - b.minY) <= 8 && abs(a.width - b.width) <= 8 && abs(a.height - b.height) <= 8
        }
        let large = windows.enumerated().filter { $0.element.frame.width >= 480 && $0.element.frame.height >= 320 }
        let calls = large.filter { item in item.element.teams && callFrames.contains { near($0, item.element.frame) } }
        // Two Teams windows in the same place (both zoomed to the full screen): which one is the call is not
        // certain, so neither is captured.
        if calls.count == 1 { return .window(index: calls[0].offset) }
        if calls.count > 1 { return .none }
        if let zoom = large.first(where: { item in
            item.element.zoom && ["zoom meeting", "zoom webinar", "schůzka zoom"].contains { item.element.title.lowercased().contains($0) }
        }) {
            return .window(index: zoom.offset)
        }
        return .none
    }

    /// Part of a call window where shared content shows: without the title bar and toolbar at the top and the
    /// captions at the bottom. The right side (chat, people, transcript panel) is left out only when it looks
    /// like a panel: lines that start right of 74 % and none that cross that edge, so a slide filling the width
    /// keeps its right column. Vision boxes have their origin bottom left.
    static func stageBoxes(_ boxes: [CGRect]) -> [Bool] {
        let band = boxes.map { $0.midY > 0.12 && $0.midY < 0.86 }
        let edge: CGFloat = 0.74
        let inBand = zip(boxes, band).filter { $0.1 }.map(\.0)
        let right = inBand.filter { $0.minX >= edge - 0.02 }
        let crossing = inBand.filter { $0.minX < edge - 0.02 && $0.maxX > edge + 0.02 }
        let panel = right.count >= 3 && crossing.isEmpty
        return zip(boxes, band).map { box, inside in inside && !(panel && box.minX >= edge - 0.02) }
    }

}

/// Takes screenshots of a screen shared in the call while a meeting records (`ScreenPick` decides when).
/// - Samples the call window every 2 s at 320 px wide: about a millisecond of work and a small GPU copy.
/// - Text is read only when the screen has just settled on something new, a few times a minute at most; the full
///   picture is saved only when the text on the stage makes a shared screen.
/// - The list of windows is asked for at most every 10 s, also when no call window was found.
/// - Runs on the main actor's timer, the capture and reading off it; never two at once.
@MainActor
final class ScreenWatch {
    static let interval: TimeInterval = 2
    static let minimumGap: TimeInterval = 8
    static let maximumScreens = 150
    static let maximumWidth = 2_560
    static let thumbnailWidth = 800
    /// Ticks between two looks at the window list.
    static let findEvery = 5

    private var timer: Timer?
    private var transcript: URL?
    private var startedAt: Date?
    private var names: () -> [String] = { [] }
    private var tracker = ScreenPick.Tracker()
    private var busy = false
    private var ticks = 0
    private var count = 0
    private var lastText = ""
    private var lastSavedAt: Date?
    private var filter: SCContentFilter?
    private var source = "teams"
    private var nextFind = 0
    private var stats = (samples: 0, read: 0, turnedDown: 0, saved: 0)
    /// Changes at every begin and finish: a capture still running from an old recording does not write.
    private var generation = 0
    /// Called with the transcript URL after each saved screenshot, so an open meeting shows it.
    var onSaved: ((URL) -> Void)?

    var isRunning: Bool { timer != nil }

    /// `names`: people of the call, read only when a screen is judged (cheap: from the saved participants).
    func begin(transcript: URL, startedAt: Date, names: @escaping () -> [String]) {
        finish()
        generation += 1
        self.transcript = transcript
        self.startedAt = startedAt
        self.names = names
        tracker = ScreenPick.Tracker()
        let existing = MeetingScreens.load(for: transcript)
        count = existing.count
        lastText = existing.last?.ocrText ?? ""
        lastSavedAt = nil
        filter = nil
        nextFind = 0
        ticks = 0
        stats = (0, 0, 0, 0)
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func finish() {
        guard timer != nil || transcript != nil else { return }
        timer?.invalidate()
        timer = nil
        if transcript != nil {
            Diagnostics.log("obrazovka", "konec: vzorků \(stats.samples), čteno \(stats.read), odmítnuto \(stats.turnedDown), uloženo \(stats.saved)")
        }
        transcript = nil
        generation += 1
    }

    private func tick() {
        ticks += 1
        guard !busy, let transcript, let startedAt else { return }
        // A hot or saving Mac: one sample in three.
        let thermal = ProcessInfo.processInfo.thermalState
        if (thermal == .serious || thermal == .critical || ProcessInfo.processInfo.isLowPowerModeEnabled), ticks % 3 != 0 { return }
        guard count < Self.maximumScreens else { return }
        if filter == nil, ticks < nextFind { return }
        busy = true
        let generation = self.generation
        Task { [weak self] in
            await self?.sample(transcript: transcript, startedAt: startedAt, generation: generation)
            self?.busy = false
        }
    }

    private func sample(transcript: URL, startedAt: Date, generation: Int) async {
        if ticks >= nextFind {
            nextFind = ticks + Self.findEvery
            await findTarget()
        }
        guard generation == self.generation, let filter else { return }
        guard let small = await capture(filter, width: 320) else {
            self.filter = nil
            return
        }
        stats.samples += 1
        let signature = ScreenPick.signature(of: small)
        guard tracker.feed(signature) else { return }
        if let last = lastSavedAt, Date().timeIntervalSince(last) < Self.minimumGap {
            tracker.rearm()
            return
        }
        let t = Date().timeIntervalSince(startedAt)
        guard let full = await capture(filter, width: Self.maximumWidth) else {
            tracker.rearm()
            return
        }
        stats.read += 1
        let text = await Self.readStage(full)
        guard generation == self.generation else { return }
        guard ScreenPick.isContent(text, names: names()) else {
            tracker.turnDown(signature)
            stats.turnedDown += 1
            return
        }
        if ScreenPick.similarity(lastText, text) >= ScreenPick.sameText {
            tracker.accept(signature)
            return
        }
        let folder = MeetingScreens.folder(for: transcript)
        // The list on disk, not a copy kept here: a screenshot deleted meanwhile stays deleted.
        var list = MeetingScreens.load(for: transcript)
        let name = MeetingScreens.fileName(number: MeetingScreens.nextNumber(list), t: t)
        guard generation == self.generation else { return }
        let image = folder.appendingPathComponent(name)
        let thumbnail = folder.appendingPathComponent(MeetingScreens.thumbnailName(name))
        let folderExisted = FileManager.default.fileExists(atPath: folder.path)
        do {
            try await Task.detached(priority: .utility) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try VideoAnalysis.writeJPEG(full, to: folder.appendingPathComponent(name), quality: 0.8)
                if let thumb = MeetingScreens.scaled(full, width: ScreenWatch.thumbnailWidth) {
                    try? VideoAnalysis.writeJPEG(thumb, to: folder.appendingPathComponent(MeetingScreens.thumbnailName(name)), quality: 0.75)
                }
            }.value
            guard generation == self.generation else {
                // Stopped while writing: the pictures would not be listed anywhere.
                try? FileManager.default.removeItem(at: image)
                try? FileManager.default.removeItem(at: thumbnail)
                if !folderExisted { try? FileManager.default.removeItem(at: folder) }
                return
            }
            list = MeetingScreens.load(for: transcript)
            list.append(MeetingScreen(file: name, time: VideoTime.clock(t), t: (t * 100).rounded() / 100,
                                      ocrText: text, source: source))
            try MeetingScreens.save(list, for: transcript)
            count = list.count
            lastText = text
            tracker.accept(signature)
            lastSavedAt = Date()
            stats.saved += 1
            Diagnostics.log("obrazovka", "uloženo \(name) (\(source)), text \(text.count) znaků")
            onSaved?(transcript)
        } catch {
            Diagnostics.log("obrazovka", "uložení selhalo: \(error.localizedDescription)")
        }
    }

    /// The confirmed call window among the windows on screen (see `ScreenPick.target`).
    private func findTarget() async {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else {
            filter = nil
            return
        }
        // Every layer: Teams' sharing bar floats above the other windows.
        let windows = content.windows.filter { $0.isOnScreen }
        let described = windows.map { window -> (title: String, frame: CGRect, teams: Bool, zoom: Bool) in
            let bundle = window.owningApplication?.bundleIdentifier ?? ""
            return (window.title ?? "", window.frame, TeamsDetector.bundleIDs.contains(bundle), bundle == "us.zoom.xos")
        }
        switch ScreenPick.target(windows: described, callFrames: TeamsDetector.callFrames) {
        case .window(let index):
            let window = windows[index]
            if filter == nil { Diagnostics.log("obrazovka", "sleduji okno hovoru (\(described[index].zoom ? "zoom" : "teams"))") }
            filter = SCContentFilter(desktopIndependentWindow: window)
            source = described[index].zoom ? "zoom" : "teams"
        case .none:
            filter = nil
        }
    }

    private func capture(_ filter: SCContentFilter, width: Int) async -> CGImage? {
        let rect = filter.contentRect
        guard rect.width > 0, rect.height > 0 else { return nil }
        let native = rect.width * CGFloat(filter.pointPixelScale)
        let targetWidth = min(CGFloat(width), native)
        let configuration = SCStreamConfiguration()
        configuration.width = max(2, Int(targetWidth))
        configuration.height = max(2, Int(targetWidth * rect.height / rect.width))
        configuration.showsCursor = false
        configuration.capturesAudio = false
        return try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
    }

    /// Text on the stage of the call window (`ScreenPick.stageBoxes`): Vision, accurate, Czech and English, off the
    /// main actor at utility priority. Lines in reading order.
    nonisolated static func readStage(_ image: CGImage) async -> String {
        await Task.detached(priority: .utility) { () -> String in
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            let settings = VideoAnalysis.ocrSettings(wanted: VideoAnalysis.ocrLanguages(for: nil),
                                                     supported: (try? request.supportedRecognitionLanguages()) ?? [])
            request.usesLanguageCorrection = settings.correction
            request.automaticallyDetectsLanguage = settings.detect
            if !settings.languages.isEmpty { request.recognitionLanguages = settings.languages }
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            guard (try? handler.perform([request])) != nil else { return "" }
            let results: [VNRecognizedTextObservation] = request.results ?? []
            let keep: [Bool] = ScreenPick.stageBoxes(results.map { $0.boundingBox })
            var kept: [VNRecognizedTextObservation] = []
            for (observation, inside) in zip(results, keep) where inside { kept.append(observation) }
            kept.sort { a, b in
                let ay = a.boundingBox.midY, by = b.boundingBox.midY
                if abs(ay - by) > 0.01 { return ay > by }
                return a.boundingBox.minX < b.boundingBox.minX
            }
            let lines: [String] = kept.compactMap { $0.topCandidates(1).first?.string }
            return lines.joined(separator: "\n")
        }.value
    }
}
