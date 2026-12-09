import AppKit
import AVFoundation
import Foundation

/// Selftests of the "Videa" integration: the section behind its switch, the connector's video tools on a
/// temporary folder (with path traversal attempts), a switched-off library that starts nothing, and the English
/// texts of the page. No network and no tool is run.
extension SelfTest {
    static func videoIntegration() {
        videoSectionSwitch()
        videoConnector()
        videoLibrarySuspend()
        videoPageLocalization()
        videoReviewFixes()
    }

    static func videoSectionSwitch() {
        let off = AppSection.mainRows(videosEnabled: false), on = AppSection.mainRows(videosEnabled: true)
        check(!off.contains(.videos) && !AppSection.mainRows.contains(.videos), "videos: no sidebar row while the switch is off")
        check(on.firstIndex(of: .videos) == on.firstIndex(of: .meetings).map { $0 + 1 } && on.count == off.count + 1
              && on.filter { $0 != .videos } == off, "videos: the row follows Schůzky while the switch is on")
        check(AppSection.restored("videos", videosEnabled: false) == .meetings
              && AppSection.restored("videos", videosEnabled: true) == .videos
              && AppSection.restored("story", videosEnabled: false) == .story
              && AppSection.restored(nil, videosEnabled: true) == .meetings
              && AppSection.restored("nonsense", videosEnabled: true) == .meetings,
              "videos: a remembered Videa opens Schůzky while the switch is off")
        check(AppModel.videosEnabledKey == "videosEnabled" && AppSection.videos.icon == "play.rectangle"
              && AppSection.videos.title == "Videa", "videos: switch key, icon and title")
    }

    static func videoConnector() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-selftest-mcp-videos-\(UUID().uuidString)", isDirectory: true)
        let meetings = root.appendingPathComponent("meetings", isDirectory: true)
        let videos = root.appendingPathComponent("Videa", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try? FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)

        var talk = VideoRecord(id: "jNQXAC9IVRw", url: "https://www.youtube.com/watch?v=jNQXAC9IVRw", addedAt: Date(timeIntervalSince1970: 1_000))
        talk.title = "Přednáška o kampaních"
        talk.channel = "Kanál Test"
        talk.duration = 754
        talk.uploadDate = "20261201"
        talk.status = .done
        talk.kind = .presentation
        talk.transcriptSource = "youtube-manual:cs"
        talk.chapters = [.init(start: 0, title: "Úvod"), .init(start: 30, title: "Čísla")]
        var queued = VideoRecord(id: "aqz-KE-bpKQ", url: "https://www.youtube.com/watch?v=aqz-KE-bpKQ", addedAt: Date(timeIntervalSince1970: 2_000))
        queued.title = "Návod na tabulky"
        try? VideoStore.save(talk, root: videos)
        try? VideoStore.save(queued, root: videos)
        // Not a video: a folder whose name is no id, holding a copy of a record.
        let stray = videos.appendingPathComponent("not-an-id", isDirectory: true)
        try? FileManager.default.createDirectory(at: stray, withIntermediateDirectories: true)
        try? VideoStore.encoder.encode(talk).write(to: VideoStore.recordURL(stray))

        if let folder = VideoStore.folder(for: talk.id, root: videos) {
            try? VideoStore.writeJSON([VideoSegment(start: 0, end: 10, text: "Dobrý den, začneme."),
                                       VideoSegment(start: 31, end: 40, text: "Kampaň vyšla nad plán.")],
                                      to: VideoStore.transcriptJSONURL(folder))
            try? "## Hlavní body\n- Kampaň vyšla nad plán".write(to: VideoStore.summaryURL(folder), atomically: true, encoding: .utf8)
            for directory in [VideoStore.slidesFolder(folder), VideoStore.snapshotsFolder(folder), VideoStore.clipsFolder(folder)] {
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            FileManager.default.createFile(atPath: folder.appendingPathComponent("slides/s001_00-05.jpg").path, contents: Data([1]))
            FileManager.default.createFile(atPath: VideoStore.snapshotsFolder(folder).appendingPathComponent("01_01-02.jpg").path, contents: Data([1]))
            FileManager.default.createFile(atPath: VideoStore.clipsFolder(folder).appendingPathComponent("01_00-10_00-20.mp4").path, contents: Data([1]))
            // A hand-edited slides.json pointing outside the slides folder: those entries are never named or read.
            let slides = [VideoSlide(file: "slides/s001_00-05.jpg", time: "00:05", t: 5, heldSeconds: 4, alsoAt: ["02:00"], ocrText: "Agenda\nVýsledky"),
                          VideoSlide(file: "../../../../etc/hosts", time: "00:06", t: 6, heldSeconds: 3, alsoAt: [], ocrText: "hosts"),
                          VideoSlide(file: "slides/../video.json", time: "00:07", t: 7, heldSeconds: 3, alsoAt: [], ocrText: "record"),
                          VideoSlide(file: "/etc/hosts", time: "00:08", t: 8, heldSeconds: 3, alsoAt: [], ocrText: "absolute")]
            try? VideoStore.writeJSON(slides, to: VideoStore.slidesJSONURL(folder))
        }

        check(VideoStore.isSafeSlideFile("slides/s001_00-05.jpg") && !VideoStore.isSafeSlideFile("../slides/a.jpg")
              && !VideoStore.isSafeSlideFile("slides/../video.json") && !VideoStore.isSafeSlideFile("slides/..")
              && !VideoStore.isSafeSlideFile("/etc/hosts") && !VideoStore.isSafeSlideFile("slides/a/b.jpg")
              && !VideoStore.isSafeSlideFile("slides/") && !VideoStore.isSafeSlideFile("snimky/01_00-01.jpg"),
              "video slides: only plain files inside slides/ are used")

        func toolNames(_ videoRoot: URL?) -> [String] {
            ((MCPConnector.handle(["jsonrpc": "2.0", "id": 1, "method": "tools/list"], folder: meetings, videos: videoRoot)?["result"]
              as? [String: Any])?["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
        }
        let offTools = toolNames(nil), onTools = toolNames(videos)
        check(!offTools.contains("list_videos") && !offTools.contains("get_video") && offTools.contains("list_meetings"),
              "connector: no video tools while the switch is off")
        check(onTools.contains("list_videos") && onTools.contains("get_video") && onTools.contains("get_meeting"),
              "connector: video tools listed while the switch is on")
        func instructions(_ videoRoot: URL?) -> String {
            ((MCPConnector.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize"], folder: meetings, videos: videoRoot)?["result"]
              as? [String: Any])?["instructions"] as? String) ?? ""
        }
        check(!instructions(nil).contains("list_videos") && instructions(videos).contains("list_videos"),
              "connector: instructions name the video tools only while the switch is on")
        let offCall = MCPConnector.handle(["jsonrpc": "2.0", "id": 2, "method": "tools/call",
                                           "params": ["name": "list_videos", "arguments": [String: Any]()]], folder: meetings, videos: nil)
        check((offCall?["result"] as? [String: Any])?["isError"] as? Bool == true, "connector: list_videos refused while the switch is off")

        let list = MCPConnector.callVideoTool("list_videos", [:], root: videos)
        check(!list.isError && list.text.hasPrefix("- id: aqz-KE-bpKQ") && list.text.contains("- id: jNQXAC9IVRw | Přednáška o kampaních")
              && list.text.contains("délka: 12:34") && list.text.contains("souhrn: ano") && list.text.contains("slidů: 1")
              && list.text.contains("stav: ve frontě") && !list.text.contains("not-an-id")
              && list.text.components(separatedBy: "\n").count == 2,
              "connector: list_videos newest first with status, summary and slide count \(list.text)")
        let filtered = MCPConnector.callVideoTool("list_videos", ["query": "prednaska"], root: videos)
        check(filtered.text.contains("jNQXAC9IVRw") && !filtered.text.contains("aqz-KE-bpKQ"), "connector: list_videos filter ignores diacritics")

        let one = MCPConnector.callVideoTool("get_video", ["id": "jNQXAC9IVRw"], root: videos)
        let slidePath = videos.appendingPathComponent("jNQXAC9IVRw/slides/s001_00-05.jpg").path
        check(!one.isError && one.text.hasPrefix("# Přednáška o kampaních") && one.text.contains("## Shrnutí\n## Hlavní body")
              && one.text.contains("- [00:05] \(slidePath) (znovu v 02:00)") && one.text.contains("Text na obrazovce: Agenda / Výsledky")
              && one.text.contains("01_01-02.jpg") && one.text.contains("[00:10–00:20]") && one.text.contains("- zveřejněno: 2026-12-01")
              && one.text.contains("### [00:30] Čísla") && one.text.contains("[00:31] Kampaň vyšla nad plán."),
              "connector: get_video with summary, slides (OCR, absolute paths), snapshots, clips and timed transcript")
        check(!one.text.contains("/etc/hosts") && !one.text.contains("video.json") && !one.text.contains("hosts\n")
              && !one.text.contains("absolute"), "connector: slide entries outside slides/ are not named")
        let short = MCPConnector.callVideoTool("get_video", ["id": "jNQXAC9IVRw", "transcript": false], root: videos)
        check(!short.isError && !short.text.contains("## Přepis") && short.text.contains("## Slidy"), "connector: get_video without the transcript")

        let attempts: [Any] = ["../../etc/passwd", "..", "", "/etc/passwd", "jNQXAC9IVRw/..", "jNQXAC9IVRw/../aqz-KE-bpKQ",
                               "not-an-id", "%2e%2e%2fetc", "jNQXAC9IVR?", "AAAAAAAAAAA", 42]
        let leaked = attempts.filter { !MCPConnector.callVideoTool("get_video", ["id": $0], root: videos).isError }
        check(leaked.isEmpty, "connector: get_video refuses ids that are not saved YouTube ids \(leaked)")
        check(MCPConnector.callVideoTool("get_video", [:], root: videos).isError, "connector: get_video needs an id")
        let viaHandle = MCPConnector.handle(["jsonrpc": "2.0", "id": 3, "method": "tools/call",
                                             "params": ["name": "get_video", "arguments": ["id": "jNQXAC9IVRw"]]], folder: meetings, videos: videos)
        let content = ((viaHandle?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
        check(content.hasPrefix("# Přednáška o kampaních"), "connector: get_video answers through JSON-RPC")
    }

    /// Switched off, the library keeps its videos as they were and starts nothing (no tool, no download).
    static func videoLibrarySuspend() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-selftest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VideoLibrary(root: root, tools: VideoTools(folder: root.appendingPathComponent("tools")),
                                   transcriber: { throw VideoPipeline.Failure.cancelled })
        library.suspend()
        let id = try? library.add(url: "https://youtu.be/jNQXAC9IVRw")
        check(id == "jNQXAC9IVRw" && library.record("jNQXAC9IVRw")?.status == .queued && !library.isIdle && library.isSuspended,
              "videos: a switched-off library queues without starting")
        library.suspend()
        check(library.isIdle && library.record("jNQXAC9IVRw")?.status == .queued
              && VideoStore.load(id: "jNQXAC9IVRw", root: root)?.status == .queued,
              "videos: switching off keeps the status, so the video resumes later")
        // Interrupted (status left at a working step by a crash) and pasted again: it is queued, not left hanging.
        if var record = VideoStore.load(id: "jNQXAC9IVRw", root: root) {
            record.status = .transcribing
            try? VideoStore.save(record, root: root)
        }
        let reopened = VideoLibrary(root: root, tools: VideoTools(folder: root.appendingPathComponent("tools")),
                                    transcriber: { throw VideoPipeline.Failure.cancelled })
        reopened.suspend()
        let again = try? reopened.add(url: "https://www.youtube.com/watch?v=jNQXAC9IVRw&list=PL0123456789")
        check(again == "jNQXAC9IVRw" && !reopened.isIdle && reopened.record("jNQXAC9IVRw")?.status == .transcribing,
              "videos: an interrupted video added again continues where it stopped")
        reopened.suspend()
    }

    static func videoPageLocalization() {
        let keys = [AppSection.videos.title, "Selhalo", AppModel.videosHelpText, "Videa z YouTube (experimentální)", "Vlož odkaz na YouTube video",
                    "Pro videa potřebuju stáhnout nástroje yt-dlp a deno (asi 80 MB). Stahují se jen z GitHubu a před každým spuštěním se ověří kontrolním součtem.",
                    "Snímek", "Začátek výstřižku", "Konec výstřižku", "Uložit výstřižek", "Snímky a výstřižky", "Exportovat PDF",
                    "Smazat video?", "Přesunout do Koše", "„%@“: video, přepis, slidy, snímky i výstřižky se přesunou do Koše.",
                    "Otevřít na YouTube", "Zobrazit ve Finderu", "Vyber video", "Aktualizovat nástroje", "Stáhnout nástroje",
                    "Odkaz na YouTube video", "Přidej první video", "Nejdřív spusť přehrávání", "Shrnout", "Znovu shrnout",
                    "Shrnutí se napíše na tomto Macu", "Shrnutí se nepodařilo napsat: %@", "klikni pro přehrání od toho místa",
                    "Vlož vlevo odkaz na video na YouTube. Dictum ho stáhne, přepíše, najde v něm slidy a napíše shrnutí, všechno na tomto Macu."]
        let missing = keys.filter { !L10n.hasEnglish($0) }
        check(missing.isEmpty, "videos page texts have English versions \(missing)")
    }
}

extension SelfTest {
    /// Fixes from the review of the "Videa" section: local-only video summaries, the length and disk checks, the
    /// piecewise audio reader, slide count wording, the update failure state and the on-demand summary job.
    static func videoReviewFixes() {
        // A video summary never goes to Claude, whatever the connector says; meetings keep the app's choice.
        check(MeetingSummarizer.provider(for: .video, available: .claude) == nil
              && MeetingSummarizer.provider(for: .video, available: .ollama) == .ollama
              && MeetingSummarizer.provider(for: .video, available: nil) == nil
              && MeetingSummarizer.provider(for: .meeting, available: .claude) == .claude,
              "videos: a summary uses only models on this Mac, never Claude")

        // Length and free space before a download.
        let gb: Int64 = 1_000_000_000
        check(VideoPipeline.admission(duration: 5 * 3600, estimate: nil, freeBytes: 500 * gb) == .tooLong(VideoPipeline.maximumHours)
              && VideoPipeline.admission(duration: 3600, estimate: nil, freeBytes: 500 * gb) == nil
              && VideoPipeline.admission(duration: 3600, estimate: nil, freeBytes: nil) == nil,
              "videos: over four hours refused, an hour taken")
        if case .diskFull = VideoPipeline.admission(duration: 3600, estimate: 2e9, freeBytes: 4 * gb) {
            check(true, "videos: a download larger than the free space (with a reserve) is refused")
        } else {
            check(false, "videos: a download larger than the free space (with a reserve) is refused")
        }
        check(VideoPipeline.neededBytes(duration: 100, estimate: 1_000) == 1_200 && VideoPipeline.neededBytes(duration: 100, estimate: nil) == 65_000_000,
              "videos: disk need from yt-dlp's estimate, else from the length")
        let metadata = try? VideoPipeline.parseMetadata(Data(#"{"id":"jNQXAC9IVRw","title":"T","duration":19,"filesize_approx":1234567}"#.utf8))
        check(metadata?.sizeEstimate == 1_234_567, "videos: yt-dlp's size estimate is read")

        // The sound read in pieces equals the sound read whole.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-selftest-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: file) }
        if let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2),
           let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100 * 3) {
            buffer.frameLength = 44_100 * 3
            for channel in 0..<2 {
                for i in 0..<Int(buffer.frameLength) { buffer.floatChannelData![channel][i] = Float(sin(Double(i) * 0.05 * Double(channel + 1)) * 0.3) }
            }
            do {
                let writer = try AVAudioFile(forWriting: file, settings: format.settings)
                try writer.write(from: buffer)
            } catch {
                check(false, "videos: test sound written (\(error.localizedDescription))")
            }
            let whole = (try? AudioImport.samples(from: file)) ?? []
            var pieces: [Float] = []
            if let stream = try? AudioImport.Stream(url: file) {
                while let part = try? stream.read(7_000), !part.isEmpty { pieces += part }
            }
            check(!whole.isEmpty && pieces == whole && abs(Double(whole.count) - 48_000) < 600,
                  "videos: the sound read ten minutes at a time equals the whole read (\(pieces.count) vs \(whole.count))")
        }

        // Slide counts in Czech and English plural forms.
        let previous = UserDefaults.standard.string(forKey: "appLanguage")
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: "appLanguage") }
            else { UserDefaults.standard.removeObject(forKey: "appLanguage") }
        }
        UserDefaults.standard.set("cs", forKey: "appLanguage")
        let czech = [1, 3, 5].map { VideoRecord.Kind.presentation.slideCountLine($0) } + [VideoRecord.Kind.screen.slideCountLine(2)]
        check(czech == ["1 slide, klikni pro přehrání od toho místa", "3 slidy, klikni pro přehrání od toho místa",
                        "5 slidů, klikni pro přehrání od toho místa", "2 klíčové záběry, klikni pro přehrání od toho místa"],
              "videos: slide count in Czech plural forms \(czech)")
        UserDefaults.standard.set("en", forKey: "appLanguage")
        let english = [VideoRecord.Kind.presentation.slideCountLine(1), VideoRecord.Kind.screen.slideCountLine(4)]
        check(english == ["1 slide, click one to play from there", "4 key frames, click one to play from there"],
              "videos: slide count in English \(english)")
        let phase = VideoTools.Phase.updateFailed("offline")
        check(!phase.isActive && phase.label == "The tools could not be updated: offline",
              "videos: a failed update is its own state, not a missing install")

        // "Shrnout" on a done video queues a summary-only job; stopped, the video stays done.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-selftest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var done = VideoRecord(id: "jNQXAC9IVRw", url: "https://www.youtube.com/watch?v=jNQXAC9IVRw")
        done.status = .done
        done.duration = 19
        try? VideoStore.save(done, root: root)
        let library = VideoLibrary(root: root, tools: VideoTools(folder: root.appendingPathComponent("tools")),
                                   transcriber: { throw VideoPipeline.Failure.cancelled })
        library.suspend()
        library.summarize(id: "jNQXAC9IVRw")
        let queued = library.record("jNQXAC9IVRw")?.status == .queued && !library.isIdle
        library.cancel(id: "jNQXAC9IVRw")
        check(queued && library.record("jNQXAC9IVRw")?.status == .done && library.record("jNQXAC9IVRw")?.error == nil && library.isIdle,
              "videos: a new summary is queued, and stopped before it runs the video stays done")
        library.summarize(id: "jNQXAC9IVRw")
        library.suspend()
        check(library.record("jNQXAC9IVRw")?.status == .done && library.isIdle, "videos: switching off drops a queued summary, the video stays done")
    }
}
