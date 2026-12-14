import AppKit
import Foundation
import PDFKit

/// Selftests of the "Videa" helpers: links, times, numbering, clip ranges, subtitles, still screens, tool
/// checksums, the DASH duration repair and the store. No network and no tool is run.
extension SelfTest {
    static func videoRules() {
        videoLinks()
        videoTimesAndNumbers()
        videoSubtitles()
        videoStillScreens()
        videoToolChecks()
        videoFragmentRepair()
        videoStoreFiles()
        videoLocalization()
        videoIntegration()
    }

    static func videoLinks() {
        let id = "jNQXAC9IVRw"
        let accepted = [
            "https://www.youtube.com/watch?v=\(id)",
            "http://youtube.com/watch?v=\(id)&t=42s",
            "https://www.youtube.com/watch?v=\(id)&list=PLxyz123&index=3",
            "https://www.youtube.com/watch?list=PLxyz123&v=\(id)",
            "youtube.com/watch?v=\(id)",
            "  https://youtu.be/\(id)?si=abc  ",
            "https://m.youtube.com/watch?v=\(id)",
            "https://music.youtube.com/watch?v=\(id)&feature=share",
            "https://www.youtube.com/shorts/\(id)",
            "https://www.youtube.com/embed/\(id)?start=10",
            "https://www.youtube-nocookie.com/embed/\(id)",
            "https://www.youtube.com/live/\(id)"
        ]
        let parsed = accepted.map { YouTubeLink.parse($0)?.id }
        check(parsed.allSatisfy { $0 == id }, "video link: watch, youtu.be, shorts, m., music., embed, live give the id \(parsed)")
        check(YouTubeLink.parse("https://youtu.be/\(id)")?.url == "https://www.youtube.com/watch?v=\(id)",
              "video link: canonical watch URL without playlist or time")
        let refused = [
            "https://www.youtube.com/playlist?list=PLxyz123",
            "https://www.youtube.com/watch?list=PLxyz123",
            "https://www.youtube.com/@channel",
            "https://vimeo.com/\(id)",
            "https://youtube.com.example.org/watch?v=\(id)",
            "https://example.org/watch?v=\(id)",
            "https://notyoutube.com/watch?v=\(id)",
            "https://www.youtube.com/watch?v=short",
            "https://www.youtube.com/watch?v=\(id)x",
            "https://www.youtube.com/watch?v=jNQXAC9IV%2F",
            "https://youtu.be/../../etc",
            "ftp://youtube.com/watch?v=\(id)",
            "javascript:alert(1)",
            "https://user:pw@youtube.com/watch?v=\(id)",
            "https://youtube.com:8080/watch?v=\(id)",
            "",
            "youtube com"
        ]
        let leaked = refused.filter { YouTubeLink.parse($0) != nil }
        check(leaked.isEmpty, "video link: playlists, other sites, bad ids and odd URLs are refused \(leaked)")
        check(YouTubeLink.isPlaylistOnly("https://www.youtube.com/playlist?list=PLxyz123")
              && YouTubeLink.isPlaylistOnly("youtube.com/watch?list=PLxyz123")
              && !YouTubeLink.isPlaylistOnly("https://www.youtube.com/watch?v=\(id)&list=PLxyz123")
              && !YouTubeLink.isPlaylistOnly("https://example.org/playlist?list=PLxyz123")
              && !YouTubeLink.isPlaylistOnly("https://www.youtube.com/@channel"),
              "video link: a playlist without a video is told apart (own message)")
        check(YouTubeLink.isValidID("a-b_C123456") && !YouTubeLink.isValidID("abc")
              && !YouTubeLink.isValidID("abc/def.ghi") && !YouTubeLink.isValidID("ábcdefghijk"),
              "video id: exactly 11 of [A-Za-z0-9_-]")
    }

    static func videoTimesAndNumbers() {
        check(VideoTime.clock(0) == "00:00" && VideoTime.clock(65.4) == "01:05" && VideoTime.clock(3599.6) == "1:00:00"
              && VideoTime.clock(3725) == "1:02:05" && VideoTime.clock(-3) == "00:00" && VideoTime.clock(.nan) == "00:00"
              && VideoTime.clock(1e20) == "277777:46:40",
              "video time: mm:ss, h:mm:ss from one hour")
        check(VideoTime.fileStamp(3725) == "1-02-05" && VideoTime.fileStamp(83) == "01-23", "video time: file stamp without colons")
        check(VideoTime.seconds("1:02:05") == 3725 && VideoTime.seconds("01:23") == 83 && VideoTime.seconds("90.5") == 90.5
              && VideoTime.seconds("a") == nil && VideoTime.seconds("1:2:3:4") == nil && VideoTime.seconds("-5") == nil,
              "video time: parse ss, mm:ss, h:mm:ss; refuse the rest")
        check(VideoStore.nextNumber(names: ["01_00-10.jpg", "07_01-00.jpg", "x.jpg", "readme", ".DS_Store"]) == 8,
              "video numbering: highest prefix plus one, not the file count")
        check(VideoStore.nextNumber(names: []) == 1 && VideoStore.nextNumber(names: ["abc_1.jpg"]) == 1,
              "video numbering: starts at 1")

        let ok = ClipRange.validate(start: 10, end: 40, duration: 100)
        check((try? ok.get()) == 10...40, "clip range: plain range accepted")
        check((try? ClipRange.validate(start: 90, end: 120, duration: 100).get()) == 90...100, "clip range: end clamped to the video")
        check((try? ClipRange.validate(start: -5, end: 3, duration: 100).get()) == 0...3, "clip range: negative start becomes 0")
        let problems = [ClipRange.validate(start: 100, end: 110, duration: 100), ClipRange.validate(start: 20, end: 20, duration: 100),
                        ClipRange.validate(start: 30, end: 10, duration: 100), ClipRange.validate(start: 0, end: 181, duration: 600)]
        let expected: [ClipRange.Problem] = [.startPastEnd, .endBeforeStart, .endBeforeStart, .tooLong(180)]
        check(zip(problems, expected).allSatisfy { result, problem in
            if case .failure(let actual) = result { return actual == problem }
            return false
        }, "clip range: start past end, empty, reversed and over 180 s refused")
        check(VideoAnalysis.clamped(500, duration: 100) == 99.5 && VideoAnalysis.clamped(-1, duration: 100) == 0
              && VideoAnalysis.clamped(42, duration: 0) == 42, "grab time clamped half a second before the end")
    }

    static func videoSubtitles() {
        let manual = """
        WEBVTT
        Kind: captions
        Language: en

        00:00:01.200 --> 00:00:03.360
        All right, so here we are, in front of the
        elephants

        00:00:05.318 --> 00:00:07.974 align:start
        <c.colorE5E5E5>Tom &amp; Jerry</c> said &quot;hi&quot; &#39;twice&#39; &gt; once &#x41;

        01:00:00.500 --> 01:00:02.000
        late line
        """
        let segments = VideoPipeline.parseVTT(manual, rolling: false)
        check(segments.count == 3, "vtt manual: one segment per cue (\(segments.count))")
        check(segments.first?.text == "All right, so here we are, in front of the elephants" && segments.first?.start == 1.2
              && segments.first.map { near($0.end, 3.36) } == true, "vtt manual: lines of a cue joined, times read")
        check(segments.dropFirst().first?.text == "Tom & Jerry said \"hi\" 'twice' > once A", "vtt manual: tags stripped, entities decoded")
        check(segments.last.map { near($0.start, 3600.5) } == true, "vtt: hour field read")

        let rolling = "WEBVTT\nKind: captions\nLanguage: en\n\n"
            + "00:00:00.000 --> 00:00:02.000 align:start position:0%\n \nhello<00:00:00.500><c> world</c>\n\n"
            + "00:00:02.000 --> 00:00:02.010 align:start position:0%\nhello world\n \n\n"
            + "00:00:02.010 --> 00:00:04.000 align:start position:0%\nhello world\nthis is new\n\n"
            + "00:00:04.000 --> 00:00:04.010\nthis is new\n \n\n"
            + "00:00:04.010 --> 00:00:06.000\nthis is new\nand the last\n"
        let auto = VideoPipeline.parseVTT(rolling, rolling: true)
        check(auto.map(\.text) == ["hello world", "this is new", "and the last"],
              "vtt auto: rolling repeats dropped, space-only lines stay inside their cue \(auto.map(\.text))")
        check(auto.map(\.start) == [0, 2.01, 4.01], "vtt auto: each new line keeps its cue start")
        check(VideoPipeline.parseVTT("WEBVTT\n\n", rolling: false).isEmpty && VideoPipeline.parseVTT("garbage", rolling: true).isEmpty,
              "vtt: no cues, no segments")
        check(VideoPipeline.htmlUnescaped("a &unknown; b & c &amp") == "a &unknown; b & c &amp", "html entities: unknown ones left alone")

        typealias P = VideoPipeline.SubtitlePick
        check(VideoPipeline.pickSubtitles(manual: ["de", "en"], auto: ["fr-orig"], metaLanguage: "fr") == P(key: "en", manual: true),
              "subtitles: wrong meta language falls back to cs, sk, en, de")
        check(VideoPipeline.pickSubtitles(manual: ["en", "de-DE"], auto: [], metaLanguage: "de-DE") == P(key: "de-DE", manual: true),
              "subtitles: the video's own language first, regional key matched")
        check(VideoPipeline.pickSubtitles(manual: ["en-GB", "fr"], auto: [], metaLanguage: nil) == P(key: "en-GB", manual: true),
              "subtitles: en-GB counts as en")
        check(VideoPipeline.pickSubtitles(manual: [], auto: ["en-orig", "cs", "de"], metaLanguage: nil) == nil,
              "subtitles: automatic captions are not used by default (local Whisper instead)")
        check(VideoPipeline.pickSubtitles(manual: [], auto: ["en-orig", "cs", "de"], metaLanguage: nil, allowAuto: true)
              == P(key: "en-orig", manual: false), "subtitles: a single -orig auto track when auto is allowed")
        check(VideoPipeline.pickSubtitles(manual: [], auto: ["en-orig", "de-orig"], metaLanguage: "fr", allowAuto: true) == nil,
              "subtitles: several -orig tracks and no hint: Whisper")
        check(VideoPipeline.pickSubtitles(manual: ["live_chat"], auto: [], metaLanguage: "en") == nil
              && VideoPipeline.pickSubtitles(manual: [], auto: [], metaLanguage: nil) == nil, "subtitles: none, or only live chat")

        let json = """
        {"id":"jNQXAC9IVRw","title":"Me at the zoo","uploader":"jawed","upload_date":"20050424","duration":19,
         "language":null,"live_status":"is_live","_type":"video",
         "chapters":[{"start_time":0,"title":"Intro","end_time":5},{"start_time":5.5,"title":"Next"}],
         "subtitles":{"en":[{"ext":"json3","url":"https://www.youtube.com/a"},{"ext":"vtt","url":"https://www.youtube.com/b"}],
                      "live_chat":[{"ext":"json","url":"https://www.youtube.com/c"}]},
         "automatic_captions":{"en-orig":[{"ext":"vtt","url":"https://www.youtube.com/d"}]}}
        """
        let metadata = try? VideoPipeline.parseMetadata(Data(json.utf8))
        check(metadata?.channel == "jawed" && metadata?.duration == 19 && metadata?.isLive == true && metadata?.isPlaylist == false
              && metadata?.chapters.map(\.start) == [0, 5.5] && metadata?.language == nil,
              "metadata: channel falls back to uploader, live status, chapters")
        check(metadata?.subtitles.keys.sorted() == ["en"] && metadata?.subtitles["en"]?["vtt"] == "https://www.youtube.com/b"
              && metadata?.automaticCaptions["en-orig"] != nil, "metadata: subtitle tracks by format, live chat dropped")

        check(VideoPipeline.progressFraction("dictum-progress 50 100 NA") == 0.5
              && VideoPipeline.progressFraction("dictum-progress 50.0 NA 200.0") == 0.25
              && VideoPipeline.progressFraction("dictum-progress 1 NA NA") == nil
              && VideoPipeline.progressFraction("[download] 10%") == nil
              && VideoPipeline.progressFraction("dictum-progress 300 100 NA") == 1, "yt-dlp progress lines read")
        check(VideoPipeline.errorMessage("WARNING: x\nERROR: [youtube] abc: Video unavailable\n") == "[youtube] abc: Video unavailable"
              && VideoPipeline.errorMessage("only line") == "only line" && VideoPipeline.errorMessage("") == "?",
              "yt-dlp error message taken from the ERROR line")
        check(VideoPipeline.outputTemplate(folder: URL(fileURLWithPath: "/tmp/a%b"), stem: "video") == "/tmp/a%%b/video.%(ext)s",
              "yt-dlp output template escapes %")
    }

    /// Synthetic 64×36 frames: still screens, noise between them, a repeat of the first screen.
    static func videoStillScreens() {
        let w = VideoAnalysis.signatureWidth, h = VideoAnalysis.signatureHeight
        let slideA = (0..<(w * h)).map { UInt8(($0 % w) * 255 / (w - 1)) }
        let slideB = (0..<(w * h)).map { UInt8((($0 / w) / 6 + ($0 % w) / 8) % 2 == 0 ? 30 : 220) }
        var seed: UInt32 = 12_345
        func noise() -> [UInt8] {
            (0..<(w * h)).map { _ in
                seed = seed &* 1_103_515_245 &+ 12_345
                return UInt8(truncatingIfNeeded: seed >> 16)
            }
        }
        // A 3 s, noise, B 3 s, noise, A 1 s (too short), noise, A 3 s.
        var frames: [[UInt8]] = Array(repeating: slideA, count: 6)
        frames += [noise(), noise()]
        frames += Array(repeating: slideB, count: 6)
        frames += [noise()]
        frames += Array(repeating: slideA, count: 2)
        frames += [noise()]
        frames += Array(repeating: slideA, count: 6)

        check(VideoAnalysis.meanAbsoluteDifference(slideA, slideA) == 0 && VideoAnalysis.meanAbsoluteDifference(slideA, noise()) > 2.5,
              "still screens: identical frames differ by 0, noise by much more")
        let runs = VideoAnalysis.stillRuns(frames)
        check(runs == [0...5, 9...13, 19...23], "still screens: runs of 2 s or more, short ones skipped \(runs)")
        let hashA = VideoAnalysis.differenceHash(slideA, width: w, height: h)
        let hashB = VideoAnalysis.differenceHash(slideB, width: w, height: h)
        let brighter = slideA.map { UInt8(min(255, Int($0) + 3)) }
        check(hashA.count == 4 && VideoAnalysis.hammingDistance(hashA, hashA) == 0
              && VideoAnalysis.hammingDistance(hashA, VideoAnalysis.differenceHash(brighter, width: w, height: h)) < 24
              && VideoAnalysis.hammingDistance(hashA, hashB) >= 24,
              "dHash: 256 bits, same slide close, different slide far (\(VideoAnalysis.hammingDistance(hashA, hashB)))")
        let picks = VideoAnalysis.pickSlides(frames)
        check(picks.map(\.index) == [4, 12], "slides: last still frame of each new screen \(picks.map(\.index))")
        check(picks.map(\.start) == [0, 9], "slides: dated from when each screen appeared \(picks.map(\.start))")
        check(picks.first?.alsoAt == [19] && picks.first?.heldSeconds == 3 && picks.last?.alsoAt == [],
              "slides: a repeated screen only adds the time it came back")
        check(VideoAnalysis.pickSlides([slideA]).isEmpty && VideoAnalysis.stillRuns([]).isEmpty, "slides: too few frames, none")

        check(VideoAnalysis.kind(newScreens: 20, duration: 300) == .screen, "kind: over 3 new screens a minute is a screen recording")
        check(VideoAnalysis.kind(newScreens: 10, duration: 60) == .presentation, "kind: short videos are never screen recordings")
        check(VideoAnalysis.kind(newScreens: 12, duration: 600) == .presentation && VideoAnalysis.kind(newScreens: 1, duration: 600) == .other,
              "kind: slides of a talk, or neither")
        check(VideoRecord.Kind.screen.slidesTitle == L10n.t("Klíčové záběry") && VideoRecord.Kind.presentation.slidesTitle == L10n.t("Slidy"),
              "kind: tab title for screen recordings")

        // 400 s at 100 samples a second, loud except a pause at 170 s: the first piece ends in the pause.
        var samples = (0..<40_000).map { Float(sin(Double($0) * 0.3) * 0.5) }
        for i in 16_950..<17_050 { samples[i] = 0 }
        let cuts = VideoPipeline.cutPoints(samples, rate: 100, target: 180, window: 20)
        check(cuts.count == 3 && cuts[0] == 0 && (16_950...17_050).contains(cuts[1]) && cuts[2] > cuts[1],
              "whisper pieces: cut in the pause near three minutes \(cuts)")
        check(VideoPipeline.cutPoints([Float](repeating: 0.1, count: 2_000), rate: 10, target: 180) == [0],
              "whisper pieces: a short recording is one piece")
        // Default pieces stay under Whisper's 30 s window, also the longer last one.
        let minutes = (0..<(16_000 * 125)).map { Float(sin(Double($0) * 0.05) * 0.3) }
        let defaultCuts = VideoPipeline.cutPoints(minutes) + [minutes.count]
        let longest = zip(defaultCuts, defaultCuts.dropFirst()).map { Double($1 - $0) / 16_000 }.max() ?? 99
        check(defaultCuts.count > 5 && longest < 30, "whisper pieces: default pieces under 30 s (longest \(longest))")
        let placed = VideoPipeline.placedSegments([(start: 1, end: 4, text: " a "), (start: 4.5, end: 4.5, text: "b"),
                                                   (start: 9, end: 9, text: "c"), (start: 10, end: 11, text: "  ")],
                                                  offset: 100, pieceSeconds: 20)
        check(placed == [VideoSegment(start: 101, end: 104, text: "a"), VideoSegment(start: 104.5, end: 109, text: "b"),
                         VideoSegment(start: 109, end: 120, text: "c")],
              "whisper pieces: segments without an end time end at the next one or the piece end \(placed)")
        check(VideoPipeline.whisperLanguage(detected: "en", meta: "ar") == "en"
              && VideoPipeline.whisperLanguage(detected: "sk", meta: "cs") == "cs"
              && VideoPipeline.whisperLanguage(detected: "sk", meta: nil) == "sk"
              && VideoPipeline.whisperLanguage(detected: "en", meta: "cs") == "en"
              && VideoPipeline.whisperLanguage(detected: nil, meta: "cs") == nil,
              "whisper language: detection wins over a wrong YouTube language, Czech relatives follow YouTube")
        let videoSummary = MeetingSummarizer.withoutNextSteps("Video o Figmě.\n\n## Rámečky\n- Frame drží design.\n\n## Další kroky\n- Žádné úkoly nezazněly.\n\n## Komponenty\n- Opakované prvky.")
        check(videoSummary == "Video o Figmě.\n\n## Rámečky\n- Frame drží design.\n\n## Komponenty\n- Opakované prvky.",
              "video summary: no next steps section \(videoSummary)")
    }

    static func videoToolChecks() {
        let hash = String(repeating: "ab", count: 32)
        let other = String(repeating: "cd", count: 32)
        let sums = "\(other)  yt-dlp\n\(hash)  yt-dlp_macos\n\(other)  yt-dlp_macos.zip\n"
        check(VideoTools.checksum(for: "yt-dlp_macos", in: sums) == hash, "tool checksum: the asset's own line, not a longer name")
        check(VideoTools.checksum(for: "deno", in: "\(hash.uppercased()) *deno\n") == hash, "tool checksum: binary marker, upper case")
        check(VideoTools.checksum(for: "anything", in: "\(hash)\n") == hash, "tool checksum: a file with a bare hash")
        check(VideoTools.checksum(for: "yt-dlp_macos", in: "\(other)  yt-dlp\nnot a hash  yt-dlp_macos\n") == nil
              && VideoTools.checksum(for: "x", in: "") == nil, "tool checksum: missing or malformed")
        let release = """
        {"tag_name":"2026.12.06","assets":[
          {"name":"yt-dlp_macos","browser_download_url":"https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.06/yt-dlp_macos"},
          {"name":"SHA2-256SUMS","browser_download_url":"https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.06/SHA2-256SUMS"},
          {"name":"evil","browser_download_url":"https://example.org/evil"},
          {"name":"plain","browser_download_url":"http://github.com/plain"}]}
        """
        let parsed = try? VideoTools.parseRelease(Data(release.utf8))
        check(parsed?.tag == "2026.12.06" && parsed?.assets.keys.sorted() == ["SHA2-256SUMS", "yt-dlp_macos"],
              "tool release: tag and https GitHub assets only")
        check((try? VideoTools.parseRelease(Data("{}".utf8))) == nil, "tool release: no tag refused")
        let now = Date()
        check(VideoTools.isUpdateDue(now: now, lastCheck: nil) && !VideoTools.isUpdateDue(now: now, lastCheck: now.addingTimeInterval(-3 * 86_400))
              && VideoTools.isUpdateDue(now: now, lastCheck: now.addingTimeInterval(-8 * 86_400))
              && VideoTools.isUpdateDue(now: now, lastCheck: now.addingTimeInterval(86_400)),
              "tool update: weekly, and when the clock went back")
        let hosts = VideoTools.allowedHosts
        check(GuardedDownload.isAllowed(URL(string: "https://release-assets.githubusercontent.com/x"), hosts: hosts)
              && !GuardedDownload.isAllowed(URL(string: "http://github.com/x"), hosts: hosts)
              && !GuardedDownload.isAllowed(URL(string: "https://github.com.example.org/x"), hosts: hosts)
              && !GuardedDownload.isAllowed(nil, hosts: hosts), "tool download: https on GitHub hosts only")
        check(VideoTools.Tool.deno.assetName.hasPrefix("deno-") && VideoTools.Tool.deno.assetName.hasSuffix("-apple-darwin.zip")
              && VideoTools.Tool.deno.checksumAssetName == VideoTools.Tool.deno.assetName + ".sha256sum"
              && VideoTools.Tool.ytdlp.checksumAssetName == "SHA2-256SUMS", "tool assets named as GitHub publishes them")

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-selftest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("abc")
        try? Data("abc".utf8).write(to: file)
        check((try? VideoTools.sha256(of: file)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "SHA-256 of a file")
        let tools = VideoTools(folder: folder)
        check(!tools.isInstalled && (try? tools.verifiedPath(of: .ytdlp)) == nil, "tools: nothing installed, nothing runs")
        let binary = folder.appendingPathComponent("yt-dlp")
        try? Data("#!/bin/sh\n".utf8).write(to: binary)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        var manifest = VideoTools.Manifest()
        manifest.tools["yt-dlp"] = .init(version: "1", sha256: (try? VideoTools.sha256(of: binary)) ?? "", installedAt: Date())
        try? VideoStore.encoder.encode(manifest).write(to: folder.appendingPathComponent("tools.json"))
        check((try? tools.verifiedPath(of: .ytdlp)) == binary, "tools: unchanged binary passes the hash check")
        try? Data("#!/bin/sh\necho changed\n".utf8).write(to: binary)
        var refusedModified = false
        do { _ = try tools.verifiedPath(of: .ytdlp) } catch { refusedModified = (error as? VideoTools.ToolError) == .modified("yt-dlp") }
        check(refusedModified, "tools: a binary changed on disk is never run")
    }

    /// A fragmented MP4 header like YouTube's DASH files: durations in mvhd, tkhd and mdhd plus mvex.
    static func videoFragmentRepair() {
        func box(_ type: String, _ body: Data) -> Data {
            var data = Data()
            let size = UInt32(body.count + 8)
            data.append(contentsOf: [UInt8(size >> 24), UInt8(size >> 16 & 0xFF), UInt8(size >> 8 & 0xFF), UInt8(size & 0xFF)])
            data.append(Data(type.utf8))
            data.append(body)
            return data
        }
        func header(durationAt offset: Int, length: Int) -> Data {
            var body = Data(count: length)
            body[offset..<(offset + 4)] = Data([0, 0x04, 0x70, 0x00])
            return body
        }
        func file(fragmented: Bool) -> Data {
            let mvhd = box("mvhd", header(durationAt: 16, length: 100))
            let tkhd = box("tkhd", header(durationAt: 20, length: 84))
            let mdhd = box("mdhd", header(durationAt: 16, length: 24))
            let trak = box("trak", tkhd + box("mdia", mdhd + box("hdlr", Data(count: 24))))
            let mvex = fragmented ? box("mvex", box("trex", Data(count: 24))) : Data()
            return box("ftyp", Data("dashiso6".utf8)) + box("moov", mvhd + mvex + trak) + box("moof", Data(count: 16)) + box("mdat", Data(count: 32))
        }
        let fields = FragmentedMP4.durationFields(in: file(fragmented: true))
        check(fields.count == 3 && fields.allSatisfy { $0.count == 4 }, "DASH repair: mvhd, tkhd and mdhd durations found \(fields)")
        check(FragmentedMP4.durationFields(in: file(fragmented: false)).isEmpty, "DASH repair: a plain mp4 is left alone")
        check(FragmentedMP4.durationFields(in: Data([0, 0, 0, 99, 0x6D])).isEmpty && FragmentedMP4.durationFields(in: Data()).isEmpty,
              "DASH repair: truncated data is no problem")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-selftest-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let original = file(fragmented: true)
        try? original.write(to: url)
        let changed = (try? FragmentedMP4.repair(url)) ?? false
        let after = (try? Data(contentsOf: url)) ?? Data()
        check(changed && after.count == original.count && fields.allSatisfy { after[$0].allSatisfy { $0 == 0 } }
              && after[0..<16] == original[0..<16], "DASH repair: durations zeroed in place, nothing else moved")
        check((try? FragmentedMP4.repair(url)) == false, "DASH repair: a second pass changes nothing")
    }

    static func videoStoreFiles() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-selftest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var record = VideoRecord(id: "jNQXAC9IVRw", url: "https://www.youtube.com/watch?v=jNQXAC9IVRw", addedAt: Date(timeIntervalSince1970: 1_000))
        record.title = "Me at the zoo"
        record.chapters = [.init(start: 0, title: "Intro"), .init(start: 100, title: "Konec")]
        record.transcriptSource = "youtube-manual:en"
        var newer = VideoRecord(id: "aqz-KE-bpKQ", url: "https://www.youtube.com/watch?v=aqz-KE-bpKQ", addedAt: Date(timeIntervalSince1970: 2_000))
        newer.status = .done
        try? VideoStore.save(record, root: root)
        try? VideoStore.save(newer, root: root)
        try? FileManager.default.createDirectory(at: root.appendingPathComponent("not-a-video"), withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: root.appendingPathComponent("AAAAAAAAAAA"), withIntermediateDirectories: true)
        check(VideoStore.list(root: root).map(\.id) == ["aqz-KE-bpKQ", "jNQXAC9IVRw"], "video store: valid folders with video.json, newest first")
        check(VideoStore.load(id: "jNQXAC9IVRw", root: root) == record, "video store: record round-trips")
        check(VideoStore.folder(for: "../../etc/x", root: root) == nil && VideoStore.folder(for: "..", root: root) == nil
              && VideoStore.load(id: "../Videa", root: root) == nil, "video store: no path outside the root")
        // A record whose id does not match its folder is not loaded.
        if let folder = VideoStore.folder(for: "BBBBBBBBBBB", root: root) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? VideoStore.encoder.encode(record).write(to: VideoStore.recordURL(folder))
        }
        check(VideoStore.load(id: "BBBBBBBBBBB", root: root) == nil, "video store: a record copied into another folder is refused")
        check(record.transcriptSourceLabel == L10n.f("YouTube titulky (ručně psané), jazyk %@", "en")
              && VideoRecord(id: "x", url: "").transcriptSourceLabel == nil, "video record: transcript source label")
        check(VideoRecord.Status.downloading.isActive && !VideoRecord.Status.done.isActive && !VideoRecord.Status.failed.isActive,
              "video record: active states")

        let segments = [VideoSegment(start: 0, end: 10, text: "First part."), VideoSegment(start: 10, end: 35, text: "Still going."),
                        VideoSegment(start: 35, end: 40, text: "New paragraph")]
        let markdown = VideoStore.transcriptMarkdown(title: "T", source: "S", segments: segments, chapters: record.chapters)
        check(markdown.contains("## 00:00 Intro") && markdown.contains("[00:00] First part. Still going.")
              && markdown.contains("[00:35] New paragraph") && markdown.contains("## 01:40 Konec\n\n(" + L10n.t("bez řeči") + ")"),
              "transcript.md: chapters, 30 s paragraphs ending at a sentence, silent chapter")
        let words = ["jablko", "motor", "řeka", "stůl", "okno", "kniha", "vlak", "most", "hrad", "pole", "les", "mrak", "dům", "cesta", "lampa", "papír"]
        var long: [VideoSegment] = []
        for i in 0..<30 {
            var lineWords: [String] = []
            for k in 0..<6 { lineWords.append(words[(i * 7 + k * 3) % words.count] + String(i)) }
            long.append(VideoSegment(start: Double(i * 5), end: Double(i * 5 + 5), text: lineWords.joined(separator: " ") + "."))
        }
        let lines = VideoStore.summaryTranscript(long).components(separatedBy: "\n\n")
        check(lines.allSatisfy { $0.firstMatch(of: MeetingMerge.linePattern) != nil } && MeetingSummarizer.hasEnoughContent(lines.joined(separator: "\n\n")),
              "summary input: meeting line format, enough content")
        let slides = [VideoSlide(file: "slides/s001_00-05.jpg", time: "00:05", t: 5, heldSeconds: 3, alsoAt: [], ocrText: "Agenda\nBod 1"),
                      VideoSlide(file: "slides/s002_00-15.jpg", time: "00:15", t: 15, heldSeconds: 2, alsoAt: [], ocrText: " ")]
        check(VideoPipeline.slideNotes(slides) == "Text na slidech:\n[00:05] Agenda · Bod 1" && VideoPipeline.slideNotes([]).isEmpty,
              "summary notes: slide text with times, empty slides skipped")

        let directory = root.appendingPathComponent("items", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in ["02_01-00_01-30.mp4", "01_00-10_00-20.mp4", "bad.mp4", "03_x.mp4"] {
            FileManager.default.createFile(atPath: directory.appendingPathComponent(name).path, contents: Data())
        }
        let clips = VideoStore.mediaItems(in: directory, pathExtension: "mp4")
        check(clips.map(\.number) == [1, 2] && clips.last?.t == 60 && clips.last?.end == 90, "clips listed by number with their range")

        // Slides PDF: rebuilt from the images still on disk; a deleted image leaves slides.json.
        if let folder = VideoStore.folder(for: "jNQXAC9IVRw", root: root) {
            let slidesFolder = VideoStore.slidesFolder(folder)
            try? FileManager.default.createDirectory(at: slidesFolder, withIntermediateDirectories: true)
            let context = CGContext(data: nil, width: 32, height: 18, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            context?.setFillColor(NSColor.systemGreen.cgColor)
            context?.fill(CGRect(x: 0, y: 0, width: 32, height: 18))
            if let image = context?.makeImage() {
                try? VideoAnalysis.writeJPEG(image, to: folder.appendingPathComponent(slides[0].file))
            }
            try? VideoStore.writeJSON(slides, to: VideoStore.slidesJSONURL(folder))
            let library = VideoLibrary(root: root, tools: VideoTools(folder: root.appendingPathComponent("tools")),
                                       transcriber: { throw VideoPipeline.Failure.cancelled })
            var pdf: URL?
            if let sources = try? library.pdfSources(id: "jNQXAC9IVRw") {
                try? VideoAnalysis.writePDF(images: sources.images, to: sources.pdf)
                pdf = sources.pdf
            }
            check(pdf.map { FileManager.default.fileExists(atPath: $0.path) } == true && VideoStore.slides(in: folder).count == 1
                  && pdf.flatMap { PDFDocument(url: $0) }.map { $0.pageCount == 1 && $0.page(at: 0)?.bounds(for: .mediaBox).size == CGSize(width: 32, height: 18) } == true,
                  "slides PDF: rebuilt page by page at the image size, missing image dropped from slides.json")
            check(library.videos.count == 2 && (try? library.add(url: "https://vimeo.com/123")) == nil, "library: lists saved videos, refuses other sites")
            check(library.record("aqz-KE-bpKQ")?.status == .done && library.isIdle, "library: a done video is not queued again")
        }
    }

    static func videoLocalization() {
        let previous = UserDefaults.standard.string(forKey: "appLanguage")
        UserDefaults.standard.set("en", forKey: "appLanguage")
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: "appLanguage") }
            else { UserDefaults.standard.removeObject(forKey: "appLanguage") }
        }
        let statuses: [VideoRecord.Status] = [.queued, .downloading, .transcribing, .analyzing, .summarizing, .done, .failed, .stopped]
        let texts = statuses.map(\.label) + [VideoRecord.Kind.screen.slidesTitle, VideoRecord.Kind.presentation.slidesTitle]
            + [VideoPipeline.Failure.invalidLink, .playlist, .live, .noVideo, .noSpeech, .cancelled, .missingMedia, .whisperModel,
               .tooLong(4), .diskFull("5 GB"), .tooLarge("6 GB"), .privateVideo, .ageRestricted, .membersOnly, .geoBlocked,
               .unavailable, .botCheck, .offline].compactMap(\.errorDescription)
            + [ClipRange.Problem.startPastEnd, .endBeforeStart, .tooLong(180)].compactMap(\.errorDescription)
            + [VideoTools.ToolError.tooLarge, .notInstalled, .unexpectedArchive, .missingAsset("a"), .checksumMismatch("a"), .modified("a"),
               .download(403), .download(429)]
                .compactMap(\.errorDescription)
            + [VideoTools.Phase.checking, .downloading(.ytdlp, 0.5), .verifying(.deno), .failed("x"), .updateFailed("x")].compactMap(\.label)
        let czech = texts.filter { text in text.contains { "ěščřžýáíéůúňťďĚŠČŘŽÝÁÍÉŮÚ".contains($0) } }
        check(czech.isEmpty, "video texts have English versions \(czech)")
    }
}
