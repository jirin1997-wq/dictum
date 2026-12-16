import Foundation

/// Shared-screen screenshots during meetings: when a screen is taken, storage, merge, summary text, placement.
extension SelfTest {
    static func meetingScreensRules() {
        screenPickRules()
        screenContentRules()
        screenStoreRules()
        screenTargetRules()
        screenLocalization()
    }

    /// Synthetic 64×36 frames: a slide that holds still is taken once; motion, a repeat and a return are not.
    private static func screenPickRules() {
        let w = ScreenPick.width, h = ScreenPick.height
        let slideA = (0..<(w * h)).map { UInt8(($0 % w) * 255 / w) }
        let slideB = (0..<(w * h)).map { i -> UInt8 in ((i / w) / 6 + (i % w) / 8) % 2 == 0 ? 20 : 230 }
        var seed: UInt64 = 7
        func noise() -> [UInt8] {
            (0..<(w * h)).map { _ in
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                return UInt8(truncatingIfNeeded: seed >> 33)
            }
        }
        var tracker = ScreenPick.Tracker()
        var fired: [Int] = []
        // 0-1 motion, 2-5 slide A, 6 motion, 7-10 slide B, 11 motion, 12-15 slide A again.
        let frames = [noise(), noise(), slideA, slideA, slideA, slideA, noise(), slideB, slideB, slideB, slideB,
                      noise(), slideA, slideA, slideA, slideA]
        for (index, frame) in frames.enumerated() where tracker.feed(frame) {
            fired.append(index)
            tracker.accept(frame)
        }
        check(fired == [4, 9], "screens: a still screen is taken once after 2 still samples, a repeat is not (\(fired))")

        var moving = ScreenPick.Tracker()
        check(!(0..<10).map { _ in noise() }.contains { moving.feed($0) }, "screens: video tiles in motion are never taken")

        // A screen turned down (faces) is not read again when the view comes back.
        var faces = ScreenPick.Tracker()
        var reads = 0
        for frame in [slideB, slideB, slideB, noise(), slideB, slideB, slideB] where faces.feed(frame) {
            reads += 1
            faces.turnDown(frame)
        }
        check(reads == 1, "screens: a screen turned down is not read again (\(reads))")

        // A screen judged too soon (gap, failed capture) is judged again at the next still sample.
        var again = ScreenPick.Tracker()
        var judged = 0
        for (index, frame) in [slideA, slideA, slideA, slideA, slideA].enumerated() where again.feed(frame) {
            judged += 1
            if index == 2 { again.rearm() } else { again.accept(frame) }
        }
        check(judged == 2, "screens: a screen not looked at is judged again (\(judged))")

        // A screen drifting slowly to other content (under the motion threshold per sample) is judged again.
        var drift = ScreenPick.Tracker()
        var steps: [[UInt8]] = [slideA, slideA, slideA]
        for k in 1...12 {
            steps.append(zip(slideA, slideB).map { a, b in UInt8((Int(a) * (12 - k) + Int(b) * k) / 12) })
        }
        steps += [slideB, slideB]
        var drifted = 0
        for frame in steps where drift.feed(frame) {
            drifted += 1
            drift.accept(frame)
        }
        check(drifted >= 2, "screens: slow drift to new content is judged again (\(drifted))")

        // A small change (cursor-free chrome, a speaker frame) still counts as the same screen.
        var brighter = slideA
        for i in 0..<200 { brighter[i] = brighter[i] &+ 6 }
        check(VideoAnalysis.meanAbsoluteDifference(slideA, brighter) < ScreenPick.still,
              "screens: a small change in a corner keeps the screen still")
    }

    private static func screenContentRules() {
        let names = ["Tomáš Krejčí", "Simona Horáková", "Petra Malá", "Karel Dvořák"]
        let gallery = "Tomáš Krejčí\nSimona Horáková (Guest)\nPetra Malá\nMuted\nKarel Dvořák\nPresenting\nRaise hand"
        let slide = "Výsledky kampaně Q4\nOtevíranost e-mailů dosáhla 41 procent\nProklik newsletteru vzrostl na 6 procent\nNové registrace za čtvrtletí 1 240"
        check(!ScreenPick.isContent(gallery, names: names), "screens: a gallery of names and tile labels is no shared screen")
        check(ScreenPick.isContent(slide, names: names), "screens: a slide with text is a shared screen")
        check(!ScreenPick.isContent("Výsledky\nQ4", names: []), "screens: two words are too little")
        check(ScreenPick.similarity(slide, slide + "\nJeště jeden řádek") >= ScreenPick.sameText,
              "screens: a document that scrolled a line reads as the same screen")
        check(ScreenPick.similarity(slide, "Plán na leden\nZimní kampaň začíná osmého ledna\nNový newsletter pro firemní zákazníky")
              < ScreenPick.sameText, "screens: another slide reads as a new screen")
    }

    private static func screenStoreRules() {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("dictum-selftest-screens-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let first = folder.appendingPathComponent("schuzka-2026-12-16_10-00 Porada.md")
        let second = folder.appendingPathComponent("schuzka-2026-12-16_10-30 Porada.md")
        try? "# Porada\n\n**Já** _00:01_: Začneme.\n".write(to: first, atomically: true, encoding: .utf8)
        try? "# Porada\n\n**Já** _00:01_: Pokračujeme.\n".write(to: second, atomically: true, encoding: .utf8)

        check(MeetingScreens.folder(for: first).lastPathComponent == "schuzka-2026-12-16_10-00 Porada.screens"
              && MeetingScreens.isScreensFolder("schuzka-2026-12-16_10-00 Porada.screens") && !MeetingScreens.isScreensFolder("Marketing"),
              "screens: the folder sits beside the transcript and is no meeting folder")
        check(MeetingScreens.isSafe("s001_00-12.jpg") && !MeetingScreens.isSafe("../x.jpg") && !MeetingScreens.isSafe(".hidden")
              && !MeetingScreens.isSafe("a/b.jpg") && !MeetingScreens.isSafe(""), "screens: only plain file names are read")
        check(MeetingScreens.fileName(number: 3, t: 754) == "s003_12-34.jpg", "screens: file name with number and clock")

        func addScreen(_ transcript: URL, _ number: Int, _ t: Double, _ text: String) -> MeetingScreen {
            let name = MeetingScreens.fileName(number: number, t: t)
            try? fm.createDirectory(at: MeetingScreens.folder(for: transcript), withIntermediateDirectories: true)
            try? Data([0xFF, 0xD8, 0xFF]).write(to: MeetingScreens.folder(for: transcript).appendingPathComponent(name))
            return MeetingScreen(file: name, time: VideoTime.clock(t), t: t, ocrText: text, source: "teams")
        }
        let a = addScreen(first, 1, 30, "Plán Q1\nRozpočet 2 mil.")
        let b = addScreen(first, 2, 10, "Úvod")
        let unsafe = MeetingScreen(file: "../evil.jpg", time: "00:05", t: 5, ocrText: "", source: "teams")
        let missing = MeetingScreen(file: "s009_00-50.jpg", time: "00:50", t: 50, ocrText: "", source: "teams")
        try? MeetingScreens.save([a, b, unsafe, missing], for: first)
        let loaded = MeetingScreens.load(for: first)
        check(loaded.map(\.file) == [b.file, a.file], "screens: loaded in time order, unsafe and missing files left out")
        check(MeetingScreens.nextNumber(loaded) == 3, "screens: numbering continues after the highest number")
        check(AppModel.companionFiles(of: first).contains(MeetingScreens.folder(for: first)),
              "screens: the folder goes with the meeting (trash, move, merge)")

        // Placement among the transcript lines.
        let entries = AppModel.parse("**Já** _00:01_: a\n\n**Eva** _00:20_: b\n\n**Já** _00:40_: c")
        let slots = MeetingScreens.slots(loaded, entries: entries)
        check(slots[1]?.map(\.file) == [b.file] && slots[2]?.map(\.file) == [a.file] && slots[3] == nil,
              "screens: each screenshot goes before the first line at or after its time")
        let late = MeetingScreen(file: "s005_09-00.jpg", time: "09:00", t: 540, ocrText: "", source: "teams")
        check(MeetingScreens.slots([late], entries: entries)[entries.count]?.count == 1, "screens: a screenshot after the last line goes last")

        // Summary text: clock, lines joined, within the limit.
        let summary = MeetingScreens.summaryText(loaded)
        check(summary == "[00:10] Úvod\n[00:30] Plán Q1 · Rozpočet 2 mil.", "screens: summary text with clocks (\(summary))")
        let many = (0..<80).map { MeetingScreen(file: "s\($0).jpg", time: VideoTime.clock(Double($0 * 30)), t: Double($0 * 30),
                                                ocrText: String(repeating: "slovo ", count: 60), source: "teams") }
        check(MeetingScreens.summaryText(many, limit: 3_000).count <= 3_000, "screens: summary text stays within its limit")
        check(MeetingScreens.summaryText([]).isEmpty, "screens: no screenshots, no summary text")

        // Merge: the second part's screenshots move onto the merged timeline, copied into the first folder.
        let c = addScreen(second, 1, 15, "Druhá část")
        try? MeetingScreens.save([c], for: second)
        try? MeetingScreens.merge(parts: [(first, 0), (second, 1_800)], into: first)
        let merged = MeetingScreens.load(for: first)
        check(merged.count == 3 && merged.last?.t == 1_815 && merged.last?.time == "30:15" && merged.last?.ocrText == "Druhá část"
              && merged.last?.file == "s003_30-15.jpg", "screens: merged parts keep their screenshots, shifted by the part's offset")
        check(fm.fileExists(atPath: MeetingScreens.imageURL(c, for: second).path),
              "screens: the later part keeps its own copy until it goes to the Trash")

        // Removal: one screenshot goes, the list follows.
        if let gone = merged.first { try? MeetingScreens.remove(gone, for: first) }
        check(MeetingScreens.load(for: first).count == 2, "screens: a deleted screenshot leaves the list")
    }

    private static func screenTargetRules() {
        typealias W = (title: String, frame: CGRect, teams: Bool, zoom: Bool)
        let callFrame = CGRect(x: 100, y: 80, width: 1400, height: 900)
        let call: W = ("Výsledky kampaně | Acme | jana@acme.cz", callFrame, true, false)
        let sameNameChat: W = ("Výsledky kampaně | Acme | jana@acme.cz", CGRect(x: 0, y: 0, width: 1700, height: 1000), true, false)
        let main: W = ("Chat | Acme | jana@acme.cz", CGRect(x: 0, y: 0, width: 1600, height: 1000), true, false)
        let bar: W = ("Sharing control bar | Acme | jana@acme.cz", CGRect(x: 1600, y: 0, width: 600, height: 60), true, false)
        let compactNoName: W = ("Meeting compact view | Acme | jana@acme.cz", CGRect(x: 0, y: 0, width: 300, height: 200), true, false)
        let safari: W = ("Výsledky kampaně – Safari", CGRect(x: 0, y: 0, width: 1800, height: 1100), false, false)
        check(ScreenPick.target(windows: [sameNameChat, main, call, safari], callFrames: [callFrame]) == .window(index: 2),
              "screens: the confirmed call window is captured, not a popped-out chat with the same name")
        check(ScreenPick.target(windows: [sameNameChat, main, safari], callFrames: []) == .none,
              "screens: no confirmed call, nothing is captured (no guessing by size)")
        check(ScreenPick.target(windows: [call, bar], callFrames: [callFrame]) == .none,
              "screens: nothing while the user shares their own screen")
        check(ScreenPick.target(windows: [call, compactNoName], callFrames: [callFrame]) == .window(index: 0),
              "screens: a compact view without a name is not taken for the user's sharing")
        let zoom: W = ("Zoom Meeting", CGRect(x: 0, y: 0, width: 1200, height: 800), false, true)
        check(ScreenPick.target(windows: [safari, zoom], callFrames: []) == .window(index: 1), "screens: a Zoom meeting window is captured")
        let slideLine = CGRect(x: 0.1, y: 0.5, width: 0.7, height: 0.05)
        let caption = CGRect(x: 0.2, y: 0.03, width: 0.5, height: 0.04)
        let toolbar = CGRect(x: 0.1, y: 0.93, width: 0.4, height: 0.03)
        let panel = (0..<4).map { CGRect(x: 0.78, y: 0.3 + Double($0) * 0.1, width: 0.18, height: 0.03) }
        let leftColumn = (0..<3).map { CGRect(x: 0.1, y: 0.3 + Double($0) * 0.1, width: 0.5, height: 0.04) }
        check(ScreenPick.stageBoxes([caption, toolbar]) == [false, false],
              "screens: captions and the toolbar are not the shared screen")
        check(ScreenPick.stageBoxes(leftColumn + panel) == [true, true, true, false, false, false, false],
              "screens: a side panel (lines only right of the stage) is left out")
        check(ScreenPick.stageBoxes([slideLine] + panel) == [true, true, true, true, true],
              "screens: a slide filling the width keeps its right column")
        let zoomed = CGRect(x: 0, y: 25, width: 1440, height: 875)
        let mainZoomed: W = ("Chat | Acme | jana@acme.cz", zoomed, true, false)
        let callZoomed: W = ("Výsledky kampaně | Acme | jana@acme.cz", zoomed, true, false)
        check(ScreenPick.target(windows: [mainZoomed, callZoomed], callFrames: [zoomed]) == .none,
              "screens: two Teams windows in the call's place, neither is captured")
    }

    private static func screenLocalization() {
        let keys = ["Sdílená obrazovka · %@", "Otevřít snímek", "Kopírovat text ze snímku", "Smazat snímek",
                    "Snímek se nepodařilo smazat: %@", "Ukládat snímky sdílené obrazovky",
                    "Během nahrávání schůzky v Teams nebo Zoomu uloží snímek, když někdo sdílí slidy, dokument nebo ukázku a obrazovka se na chvíli zastaví. Tvoje vlastní sdílení se nesnímá. Snímky jsou jen v tomto Macu, u přepisu; jejich text pomáhá souhrnu jen u místního modelu."]
        check(keys.allSatisfy { L10n.hasEnglish($0) }, "screens: every new string has English")
    }
}
