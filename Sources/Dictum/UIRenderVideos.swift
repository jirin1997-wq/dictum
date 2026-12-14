import AppKit
import SwiftUI

/// Render harness for the "Videa" section. Made-up videos (fictional titles and channels, drawn images) are written
/// to a new temporary folder; nothing of the user's is read, nothing is downloaded, no setting is saved.
///
/// DICTUM_RENDER_VARIANT:
/// - `videos`: the whole window with the sidebar, a talk open; DICTUM_RENDER_VIDEO_TAB=summary|transcript|slides|media
///   picks its tab (slides by default); DICTUM_RENDER_VIDEO=processing opens the video being transcribed instead,
///   `failed` the private one, `stopped` the one stopped before its metadata, `noslides` a done talk whose slide
///   search failed;
/// - `videos-first`: first use, no videos yet and the tools not installed (the download card);
/// - `videos-delete`: the delete confirmation's text and buttons, printed (alerts do not draw off screen);
/// - `videos-settings`: Settings → Obecné → Videa with the switch on.
extension UIRender {
    static let sampleTalkID = "Rk3vPq9TzXa"
    static let sampleProcessingID = "Qm7Lx2Wd8Yb"
    static let sampleFailedID = "Fp2Gy8Nm5Qd"
    static let sampleStoppedID = "Tz5Hn1Bq4Ka"
    static let sampleNoSlidesID = "Hn4Tz6Ks1Vc"

    static func videosPart(_ variant: String, model: AppModel) -> AnyView {
        let env = ProcessInfo.processInfo.environment
        if env["DICTUM_RENDER_DARK"] != "1" { NSApplication.shared.appearance = NSAppearance(named: .aqua) }
        let base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("dictum-render-videos-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("Videa", isDirectory: true)
        let toolsFolder = base.appendingPathComponent("Tools", isDirectory: true)
        let first = variant == "videos-first"
        if !first {
            writeSampleVideos(root: root)
            writeSampleTools(toolsFolder)
        }
        let library = VideoLibrary(root: root, tools: VideoTools(folder: toolsFolder),
                                   transcriber: { throw VideoPipeline.Failure.cancelled })
        library.previewProgress(sampleProcessingID, .init(fraction: 0.42, waitingForRecording: false))
        model.previewModelReady()
        model.previewVideos(library)
        let state = VideosViewState.shared
        let picked: [String: String] = ["processing": sampleProcessingID, "failed": sampleFailedID, "stopped": sampleStoppedID,
                                        "noslides": sampleNoSlidesID]
        state.selectedID = first ? nil : (picked[env["DICTUM_RENDER_VIDEO"] ?? ""] ?? sampleTalkID)
        if let id = state.selectedID {
            state.tabs[id] = VideosViewState.Tab(rawValue: env["DICTUM_RENDER_VIDEO_TAB"] ?? "slides") ?? .slides
            if id == sampleTalkID {
                state.clipStart = 312
                state.clipEnd = 347
            }
            if let record = library.record(id), let folder = library.folder(id) {
                VideoDetailStore.shared.load(record, folder: folder)
            }
        }
        switch variant {
        case "videos-settings":
            return AnyView(Form { VideosSettingsSection(model: model) }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
                .frame(width: 720)
                .frame(maxHeight: .infinity, alignment: .top)
                .background(Theme.canvas))
        case "videos-delete":
            let record = library.record(sampleTalkID)
            print("alert: \(L10n.t("Smazat video?"))")
            print("message: \(L10n.f("„%@“: video, přepis, slidy, snímky i výstřižky se přesunou do Koše.", record?.title ?? ""))")
            print("buttons: \(L10n.t("Přesunout do Koše")) (destructive) | \(L10n.t("Zrušit"))")
            state.pendingDelete = sampleTalkID
            return AnyView(ContentView(model: model))
        default:
            return AnyView(ContentView(model: model))
        }
    }

    /// Installed-looking tools for the picture: a manifest and two empty executable files. Never run.
    private static func writeSampleTools(_ folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var manifest = VideoTools.Manifest()
        for (tool, version) in [(VideoTools.Tool.ytdlp, "2026.12.06"), (.deno, "v2.9.8")] {
            let path = folder.appendingPathComponent(tool.fileName).path
            FileManager.default.createFile(atPath: path, contents: Data(), attributes: [.posixPermissions: 0o755])
            manifest.tools[tool.rawValue] = .init(version: version, sha256: String(repeating: "0", count: 64), installedAt: Date())
        }
        manifest.lastUpdateCheck = Date()
        try? VideoStore.encoder.encode(manifest).write(to: folder.appendingPathComponent("tools.json"))
    }

    // MARK: Made-up videos

    private static func writeSampleVideos(root: URL) {
        let now = Date()
        func record(_ id: String, _ title: String, channel: String, duration: Double, hoursAgo: Double,
                    status: VideoRecord.Status, kind: VideoRecord.Kind = .presentation) -> VideoRecord {
            var record = VideoRecord(id: id, url: "https://www.youtube.com/watch?v=\(id)", addedAt: now.addingTimeInterval(-hoursAgo * 3_600))
            record.title = title
            record.channel = channel
            record.duration = duration
            record.status = status
            record.kind = kind
            record.uploadDate = "20261124"
            record.language = "cs"
            return record
        }

        var talk = record(sampleTalkID, "Jak číst data z kampaní: od metrik k rozhodnutí", channel: "Marketing Lab",
                          duration: 1_874, hoursAgo: 2, status: .done)
        talk.transcriptSource = "youtube-manual:cs"
        talk.chapters = [.init(start: 0, title: "Úvod"), .init(start: 95, title: "Které metriky sledovat"),
                         .init(start: 310, title: "Atribuce a její pasti"), .init(start: 720, title: "Od čísel k rozhodnutí")]
        var processing = record(sampleProcessingID, "SwiftUI: navigace v aplikaci za 20 minut", channel: "Swift Dílna",
                                duration: 1_236, hoursAgo: 0.2, status: .transcribing, kind: .screen)
        processing.transcriptSource = nil
        var keynote = record(sampleNoSlidesID, "Keynote: e-commerce v roce 2027", channel: "Retail Summit", duration: 2_710,
                             hoursAgo: 30, status: .done)
        keynote.analysisError = VideoAnalysis.AnalysisError.unreadable.localizedDescription
        var failed = record(sampleFailedID, "Živě: Q&A o newsletterech", channel: "Newsletter Klub", duration: 0, hoursAgo: 50,
                            status: .failed, kind: .other)
        failed.error = VideoPipeline.Failure.privateVideo.localizedDescription
        failed.errorIsPermanent = true
        // Stopped before its metadata came: no title or channel yet.
        var stopped = VideoRecord(id: sampleStoppedID, url: "https://www.youtube.com/watch?v=\(sampleStoppedID)",
                                  addedAt: now.addingTimeInterval(-0.05 * 3_600))
        stopped.status = .stopped
        let queued = record("Wb9Cv3Xr7Ze", "Excel: kontingenční tabulky prakticky", channel: "Tabulky snadno", duration: 958,
                            hoursAgo: 0.1, status: .queued, kind: .screen)

        let palette: [(NSColor, NSColor)] = [
            (NSColor(red: 0.06, green: 0.23, blue: 0.18, alpha: 1), NSColor(red: 0.47, green: 0.98, blue: 0.68, alpha: 1)),
            (NSColor(red: 0.13, green: 0.14, blue: 0.30, alpha: 1), NSColor(red: 0.55, green: 0.70, blue: 1.00, alpha: 1)),
            (NSColor(red: 0.30, green: 0.12, blue: 0.10, alpha: 1), NSColor(red: 1.00, green: 0.72, blue: 0.45, alpha: 1)),
            (NSColor(red: 0.20, green: 0.20, blue: 0.22, alpha: 1), NSColor(red: 0.85, green: 0.85, blue: 0.88, alpha: 1)),
            (NSColor(red: 0.08, green: 0.25, blue: 0.12, alpha: 1), NSColor(red: 0.62, green: 0.90, blue: 0.40, alpha: 1)),
        ]
        for (index, item) in [stopped, talk, processing, keynote, failed, queued].enumerated() {
            try? VideoStore.save(item, root: root)
            guard let folder = VideoStore.folder(for: item.id, root: root), ![.failed, .queued, .stopped].contains(item.status) else { continue }
            let colors = palette[index % palette.count]
            if let image = drawCard(title: item.title, subtitle: item.channel ?? "", background: colors.0, accent: colors.1,
                                    size: CGSize(width: 640, height: 360)) {
                try? VideoAnalysis.writeJPEG(image, to: VideoStore.thumbURL(folder), quality: 0.85)
            }
        }

        // The talk whose slide search failed has its video, so the page offers to look again.
        if let keynoteFolder = VideoStore.folder(for: sampleNoSlidesID, root: root) {
            try? FileManager.default.createDirectory(at: VideoStore.mediaFolder(keynoteFolder), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: VideoStore.videoURL(keynoteFolder).path, contents: Data())
        }
        guard let folder = VideoStore.folder(for: sampleTalkID, root: root) else { return }
        // A stand-in media file, so the snapshot and clip buttons show as they do for a downloaded video.
        try? FileManager.default.createDirectory(at: VideoStore.mediaFolder(folder), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: VideoStore.videoURL(folder).path, contents: Data())

        let lines: [(Double, String)] = [
            (2, "Dobrý den, vítejte u dalšího dílu. Dnes se podíváme na to, jak z dat o kampaních udělat rozhodnutí."),
            (14, "Nejdřív si řekneme, které metriky opravdu sledovat, a pak projdeme typické pasti atribuce."),
            (31, "Na konci ukážu jednoduchý postup, který používáme každý týden."),
            (96, "Začněme metrikami. Otevřenost e-mailu dnes kvůli ochraně soukromí moc neřekne."),
            (118, "Mnohem lepší je proklik a hlavně konverze na webu, ideálně s hodnotou objednávky."),
            (151, "U placených kampaní sledujte náklad na akvizici a návratnost, ne jen počet kliknutí."),
            (203, "Důležité je mít stejné definice napříč týmy, jinak se čísla nikdy nepotkají."),
            (311, "Teď atribuce. Model poslední interakce přeceňuje vyhledávání a brand."),
            (347, "Model prvního kontaktu zase nadhodnocuje sociální sítě a display."),
            (402, "Prakticky doporučuji porovnávat dva modely vedle sebe a dívat se na rozdíly."),
            (468, "A hlavně testovat: holdout skupina vám řekne víc než jakýkoli model."),
            (722, "Jak z toho udělat rozhodnutí? Každý týden jedna stránka: tři čísla, jeden závěr, jeden krok."),
            (781, "Krok musí mít vlastníka a termín, jinak se z reportu stane jen archiv."),
            (840, "Tak, to je pro dnešek vše. Díky za pozornost a uvidíme se příště."),
        ]
        let segments = lines.enumerated().map { index, line in
            VideoSegment(start: line.0, end: index + 1 < lines.count ? min(lines[index + 1].0, line.0 + 25) : line.0 + 12, text: line.1)
        }
        try? VideoStore.writeJSON(segments, to: VideoStore.transcriptJSONURL(folder))
        let summary = """
        Přednáška ukazuje, jak z dat o marketingových kampaních dělat týdenní rozhodnutí místo archivu reportů.

        ## Metriky
        - Otevřenost e-mailu kvůli ochraně soukromí moc neříká; důležitější je proklik a konverze s hodnotou objednávky (01:58).
        - U placených kampaní sledovat náklad na akvizici a návratnost, ne počet kliknutí (02:31).
        - Stejné definice metrik napříč týmy (03:23).

        ## Atribuce
        - Poslední interakce přeceňuje vyhledávání a brand, první kontakt sociální sítě (05:11).
        - Porovnávat dva modely vedle sebe a ověřovat holdout testem (06:42).

        ## Další kroky
        - Zavést týdenní jednostránkový report: tři čísla, jeden závěr, jeden krok s vlastníkem a termínem (12:02).
        """
        try? summary.write(to: VideoStore.summaryURL(folder), atomically: true, encoding: .utf8)

        let slideTexts: [(Double, String, [String])] = [
            (6, "Jak číst data z kampaní", ["Od metrik k rozhodnutí", "Marketing Lab · listopad 2026"]),
            (98, "Které metriky sledovat", ["Proklik a konverze", "Hodnota objednávky", "Náklad na akvizici (CAC)", "Návratnost (ROAS)"]),
            (205, "Jedna definice pro všechny", ["Konverze = dokončená objednávka", "Okno: 7 dní po prokliku", "Zdroj pravdy: e-shop"]),
            (315, "Pasti atribuce", ["Poslední interakce přeceňuje brand", "První kontakt přeceňuje sociální sítě", "Řešení: dva modely vedle sebe"]),
            (470, "Holdout test", ["10 % zákazníků bez kampaně", "Rozdíl = skutečný přínos", "Běží aspoň 2 týdny"]),
            (725, "Týdenní report na 1 stránku", ["3 čísla", "1 závěr", "1 krok · vlastník · termín"]),
        ]
        let slidesFolder = VideoStore.slidesFolder(folder)
        try? FileManager.default.createDirectory(at: slidesFolder, withIntermediateDirectories: true)
        var slides: [VideoSlide] = []
        for (number, item) in slideTexts.enumerated() {
            guard let image = drawSlide(title: item.1, bullets: item.2, number: number + 1) else { continue }
            let name = String(format: "s%03d_%@.jpg", number + 1, VideoTime.fileStamp(item.0))
            try? VideoAnalysis.writeJPEG(image, to: slidesFolder.appendingPathComponent(name))
            slides.append(VideoSlide(file: "slides/" + name, time: VideoTime.clock(item.0), t: item.0, heldSeconds: 40,
                                     alsoAt: number == 1 ? ["14:05"] : [], ocrText: ([item.1] + item.2).joined(separator: "\n")))
        }
        try? VideoStore.writeJSON(slides, to: VideoStore.slidesJSONURL(folder))

        let snapshots = VideoStore.snapshotsFolder(folder), clips = VideoStore.clipsFolder(folder)
        try? FileManager.default.createDirectory(at: snapshots, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: clips, withIntermediateDirectories: true)
        for (number, t) in [(1, 152.0), (2, 403.0)] {
            if let image = drawSlide(title: number == 1 ? "CAC a ROAS po kanálech" : "Dva modely vedle sebe",
                                     bullets: ["Vyhledávání", "Sociální sítě", "E-mail"], number: 0) {
                try? VideoAnalysis.writeJPEG(image, to: snapshots.appendingPathComponent(String(format: "%02d_%@.jpg", number, VideoTime.fileStamp(t))))
            }
        }
        FileManager.default.createFile(atPath: clips.appendingPathComponent("01_07-48_08-20.mp4").path, contents: Data())
    }

    /// A 16:9 picture with a title, for thumbnails.
    private static func drawCard(title: String, subtitle: String, background: NSColor, accent: NSColor, size: CGSize) -> CGImage? {
        draw(size: size) { rect in
            background.setFill()
            rect.fill()
            accent.withAlphaComponent(0.25).setFill()
            NSBezierPath(ovalIn: NSRect(x: rect.width * 0.55, y: -rect.height * 0.3, width: rect.width * 0.7, height: rect.width * 0.7)).fill()
            let titleStyle: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 40, weight: .bold), .foregroundColor: NSColor.white]
            (title as NSString).draw(in: NSRect(x: 36, y: 90, width: rect.width - 72, height: 200), withAttributes: titleStyle)
            let subStyle: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 22, weight: .medium), .foregroundColor: accent]
            (subtitle as NSString).draw(at: NSPoint(x: 36, y: 40), withAttributes: subStyle)
        }
    }

    /// A white slide with a title and bullets.
    private static func drawSlide(title: String, bullets: [String], number: Int) -> CGImage? {
        draw(size: CGSize(width: 1280, height: 720)) { rect in
            NSColor.white.setFill()
            rect.fill()
            NSColor(red: 0.06, green: 0.23, blue: 0.18, alpha: 1).setFill()
            NSRect(x: 0, y: rect.height - 16, width: rect.width, height: 16).fill()
            let titleStyle: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 64, weight: .bold),
                                                              .foregroundColor: NSColor(red: 0.06, green: 0.23, blue: 0.18, alpha: 1)]
            (title as NSString).draw(at: NSPoint(x: 90, y: rect.height - 170), withAttributes: titleStyle)
            let bulletStyle: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 40), .foregroundColor: NSColor.darkGray]
            for (index, bullet) in bullets.enumerated() {
                ("•  " + bullet as NSString).draw(at: NSPoint(x: 100, y: rect.height - 290 - CGFloat(index) * 80), withAttributes: bulletStyle)
            }
            if number > 0 {
                let small: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 24), .foregroundColor: NSColor.gray]
                ("\(number)" as NSString).draw(at: NSPoint(x: rect.width - 70, y: 30), withAttributes: small)
            }
        }
    }

    private static func draw(size: CGSize, _ body: (NSRect) -> Void) -> CGImage? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        body(NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage
    }
}
