import AppKit
import AVFoundation
import CoreMedia
import Carbon.HIToolbox
import Foundation
import ObjCExceptions
import Security

/// Built-in checks of the pure logic. Run with `DICTUM_SELFTEST=1 .build/debug/Dictum`.
/// Prints one line per check, then exits with status 0 if all pass, 1 otherwise.
/// Needs no XCTest (not in the Command Line Tools), so it runs on the same binary as the app.
@MainActor
enum SelfTest {
    static var failures = 0
    static var passes = 0

    static func check(_ condition: Bool, _ name: String) {
        if condition { passes += 1 } else { failures += 1 }
        print("\(condition ? "PASS" : "FAIL")  \(name)")
    }

    static func near(_ a: Double, _ b: Double, _ tolerance: Double = 1e-6) -> Bool {
        abs(a - b) <= tolerance
    }

    static func run() -> Int32 {
        audioRoundTrip()
        audioRejectsGarbage()
        chunking()
        cosineBasics()
        profileMatching()
        profileImprove()
        transcriptParsing()
        sidecarNames()
        teamsTitles()
        teamsTracker()
        dictationNoise()
        shortcutChange()
        objcExceptions()
        launcherZone()
        meetingLibrary()
        localModel()
        ollamaAutoSetup()
        gaugeArc()
        meetTitles()
        ruleSummary()
        meetingNames()
        bundledFonts()
        audioCuts()
        refineUnits()
        transcriptEditing()
        learningRules()
        teamsParticipants()
        dictationKeys()
        meetingMerge()
        diagnosticsBasics()
        teamsSpeakers()
        teamsSpeakerFixes()
        echoAndColors()
        transcriptSearch()
        speakerNaming()
        meetingLanguageRules()
        meetingTitleRules()
        summaryInput()
        calendarRules()
        sharingRules()
        promptEchoRules()
        dictationShortcutLabel()
        nameSpellingRules()
        speakerUnify()
        writingFeatures()
        audioImport()
        localizationCoverage()
        mcpConnector()
        noiseInsideLines()
        liveVoices()
        shortcuts()
        deadlines()
        diarizerLifecycle()
        autoStopRules()
        titleFillers()
        bleedGate()
        captureGaps()
        voicesAndChannels()
        cleanupRules()
        feedbackRules()
        meetingStatsRules()
        oneToOneCalls()
        profileCleanup()
        recordingSpool()
        performanceLine()
        callEndTimelines()
        placeholderStatuses()
        recordingCounter()
        speakerPickAndMove()
        micOnlyVoices()
        mergeIntoMe()
        micUnitLabels()
        levelBars()
        calendarAgenda()
        lineSplitting()
        accountRules()
        videoRules()
        loadRules()
        meetingLoadRules()
        meetingPeopleRules()
        meetingScreensRules()
        print("\(passes) passed, \(failures) failed")
        return failures == 0 ? 0 : 1
    }

    static func audioRoundTrip() {
        let mic: [Float] = (0..<1_000).map { sin(Float($0) * 0.05) * 0.8 }
        let system: [Float] = (0..<700).map { cos(Float($0) * 0.03) * 0.5 }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-selftest-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            try AudioFile.write(mic: mic, system: system, to: url)
            let back = try AudioFile.read(from: url)
            check(back.mic.count == 1_000 && back.system.count == 1_000, "WAV keeps length of both channels")
            let micOK = zip(back.mic, mic).allSatisfy { abs($0 - $1) <= 0.0005 }
            check(micOK, "WAV left channel (mic) round-trips")
            let systemOK = zip(back.system, system).allSatisfy { abs($0 - $1) <= 0.0005 }
            check(systemOK, "WAV right channel (system) round-trips")
            check(abs(back.system[999]) <= 0.0005, "shorter channel is padded with silence")
        } catch {
            check(false, "WAV write/read did not throw: \(error)")
        }
    }

    static func audioRejectsGarbage() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-selftest-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try? Data("not a wave file at all".utf8).write(to: url)
        check((try? AudioFile.read(from: url)) == nil, "non-WAV file is rejected")
    }

    static func chunking() {
        let lines = (0..<50).map { "řádek \($0) " + String(repeating: "x", count: 30) }
        let blocks = MeetingSummarizer.chunked(lines, limit: 400)
        check(blocks.flatMap { $0 } == lines, "summary chunks keep order and lose no line")
        let limitOK = blocks.allSatisfy { block in block.reduce(0) { $0 + $1.count + 1 } <= 401 }
        check(limitOK, "summary chunks stay under the limit")
        check(blocks.count > 1, "long transcript is split into several chunks")
        check(MeetingSummarizer.chunked([], limit: 100).isEmpty, "empty transcript gives no chunks")
    }

    static func cosineBasics() {
        check(near(Double(cosine([1, 0, 0], [1, 0, 0])), 1), "cosine of identical vectors is 1")
        check(near(Double(cosine([1, 0], [0, 1])), 0), "cosine of orthogonal vectors is 0")
        check(cosine([], []) == 0, "cosine of empty vectors is 0")
    }

    static func profileMatching() {
        let anna = SpeakerProfile(name: "Anna", embedding: [1, 0, 0, 0], seconds: 30)
        let petr = SpeakerProfile(name: "Petr", embedding: [0, 1, 0, 0], seconds: 30)
        check(SpeakerProfile.best(for: [0.9, 0.1, 0, 0], in: [anna, petr])?.name == "Anna", "similar voice matches its profile")
        check(SpeakerProfile.best(for: [0, 0, 1, 0], in: [anna, petr]) == nil, "unrelated voice matches nobody")
        check(SpeakerProfile.best(for: [1, 0, 0, 0], in: []) == nil, "no profiles, no match")
    }

    static func profileImprove() {
        var profile = SpeakerProfile(name: "Anna", embedding: [1, 0], seconds: 30)
        profile.improve(with: [0, 1], seconds: 10)
        check(near(Double(profile.embedding[0]), 0.75, 1e-5) && near(Double(profile.embedding[1]), 0.25, 1e-5),
              "profile refinement is a weighted average")
        check(near(profile.seconds, 40), "profile refinement adds seconds")

        // Sliding window: a long-learned voice still moves (it froze at 300 s before 2026-11-30).
        var user = VoiceProfile(embedding: [1, 0], seconds: 5_000)
        user.improve(with: [0, 1], seconds: 60)
        check(user.embedding[1] > 0.08 && user.embedding[1] < 0.1, "a mature voice profile keeps learning, a little (\(user.embedding[1]))")
        check(VoiceProfile(embedding: [1, 0], seconds: 30).learnThreshold() < VoiceProfile(embedding: [1, 0], seconds: 90).learnThreshold(),
              "a young voice profile learns from looser matches than a mature one")

        // Naming needs a clear lead over the next saved voice.
        let anna = SpeakerProfile(name: "Anna", embedding: [1, 0, 0], seconds: 300)
        let bara = SpeakerProfile(name: "Bára", embedding: [0.8, 0.6, 0], seconds: 300)
        check(SpeakerProfile.best(for: [0.95, 0.31, 0], in: [anna, bara]) == nil, "two saved voices nearly as close: no name")
        check(SpeakerProfile.best(for: [0.6, 0, 0.8], in: [anna]) == nil, "0.60 is below the naming threshold")

        // Learning from a refined meeting.
        let roman = SpeakerProfile(name: "Roman Bílý", embedding: unit([1, 0, 0, 0]), seconds: 600)
        let simona = SpeakerProfile(name: "Simona Horáková", embedding: unit([0, 1, 0, 0]), seconds: 300)
        let me = VoiceProfile(embedding: unit([0, 0, 1, 0]), seconds: 600)
        let samples = [
            SpeakerSample(label: "Roman Bílý", embedding: unit([0.95, 0.05, 0, 0.3]), seconds: 600),
            SpeakerSample(label: "Simona Horakova", embedding: unit([0.1, 0.95, 0, 0.2]), seconds: 30),
            SpeakerSample(label: "Host 3", embedding: unit([0, 0, 0, 1]), seconds: 200),
        ]
        let lines = ["Roman Bílý": 40, "Simona Horakova": 8, "Host 3": 20]
        let learned = SpeakerLearning.learn(meeting: "m1", samples: samples, lines: lines, profiles: [roman, simona], user: me)
        check(learned.decisions.first { $0.label == "Roman Bílý" }?.learned == true
              && learned.profiles[0].learnedFrom == ["m1"] && learned.profiles[0].embedding != roman.embedding,
              "a clearly recognised named voice refines its saved voice")
        check(learned.decisions.first { $0.label == "Simona Horakova" }?.learned == false,
              "too little speech does not teach (name matched without diacritics)")
        check(!learned.decisions.contains { $0.label == "Host 3" }, "unnamed speakers never teach")
        let again = SpeakerLearning.learn(meeting: "m1", samples: samples, lines: lines, profiles: learned.profiles, user: me)
        check(again.decisions.allSatisfy { !$0.learned }, "a meeting refined again does not teach twice")
        let mixed = [SpeakerSample(label: "Roman Bílý", embedding: unit([0.75, 0.66, 0, 0]), seconds: 300)]
        check(SpeakerLearning.learn(meeting: "m2", samples: mixed, lines: ["Roman Bílý": 30], profiles: [roman, simona], user: me)
                .decisions.first?.learned == false, "a voice between two people (loudspeaker bleed) does not teach")
        check(!AppModel.mayLearnNamedVoice(unit([0.75, 0.66, 0, 0]), name: "Simona Horáková", profiles: [roman, simona], user: me),
              "naming a mixed voice by hand renames the transcript but does not learn it")
        check(AppModel.mayLearnNamedVoice(unit([0, 0, 0, 1]), name: "Nový Člověk", profiles: [roman, simona], user: me),
              "naming a new person by hand saves their voice")
    }

    static func nameSpellingRules() {
        let names = ["Adam Tkac", "Adam Tkáč", "Simona Horakova", "Simona Horáková", "Jan Novák"]
        check(NameSpelling.spelled("Adam Tkac", among: names) == "Adam Tkáč", "the spelling with diacritics wins")
        check(NameSpelling.respelled("**Adam Tkac** – poslat reminder, Simona Horakova souhlasí. Adam Tkacovi nic.", names: names)
              == "**Adam Tkáč** – poslat reminder, Simona Horáková souhlasí. Adam Tkacovi nic.",
              "names in a summary get diacritics, other words stay")
        check(NameSpelling.spelled("Petr Novák", among: names) == "Petr Novák", "an unknown name stays")
        let rule = AppModel.meetingAnswerInstructions(userName: "Jiří Novák")
        check(rule.contains("2. osobě") && rule.contains("(Jiří)"), "answers speak to the user, not about \"Jirko\"")
    }

    static func dictationShortcutLabel() {
        let rightOption = DictationKey(keyCode: 61, modifiers: 0, keyName: nil)
        let shown = DictationView.dictationShortcut([ShortcutBinding(action: .handsFree, key: rightOption, doubleTap: true),
                                                     ShortcutBinding(action: .pushToTalk, key: rightOption)])
        check(shown.caps == [rightOption.label] && !shown.caps.contains("Space"), "the dictation page shows the key set in Settings")
        check(DictationView.dictationShortcut([ShortcutBinding(action: .handsFree, key: rightOption, doubleTap: true)]).caps.first == "2×",
              "hands-free only: the double tap is shown")
    }

    static func promptEchoRules() {
        let prompt = ["MOD", "Friday", "Black", "Promo", "Thank", "Pay", "Park", "KW", "PI", "Petr"]
        check(LearnedVocabulary.isPromptEcho("Thank, Pay, Pay.", prompt: prompt), "a short echo of the prompt list is caught")
        check(LearnedVocabulary.isPromptEcho("PY, Pay, KW, Park, Pl.", prompt: prompt), "clipped prompt words count as the echo")
        check(!LearnedVocabulary.isPromptEcho("Abych měl možnost pokračovat.", prompt: prompt), "real speech is no echo")
        check(!LearnedVocabulary.isPromptEcho("Pay to Park spustíme zítra.", prompt: prompt), "a sentence with prompt words is no echo")
        check(LearnedVocabulary.isOnlyStockWords("Thank you.") && !LearnedVocabulary.isOnlyStockWords("Black Friday"),
              "silence words versus a real short dictation")
        var counts: [String: Int] = [:]
        LearnedVocabulary.add("Thank you, Petr. Dank.", to: &counts)
        check(counts["Thank"] == nil && counts["Dank"] == nil, "silence words are never learned")
    }

    static func sharingRules() {
        check(UpdateChecker.isNewer("v0.2", than: "0.1") && UpdateChecker.isNewer("0.10", than: "0.9")
              && !UpdateChecker.isNewer("0.2.0", than: "0.2") && !UpdateChecker.isNewer("0.1", than: "0.2"), "versions compare by numbers")
        let api = #"{"tag_name":"v0.3","draft":false,"prerelease":false,"body":"Opravy\nDalší","html_url":"https://github.com/a/b/releases/v0.3","assets":[{"name":"Dictum-0.3.dmg","browser_download_url":"https://github.com/a/b/releases/download/v0.3/Dictum-0.3.dmg"}]}"#
        let release = UpdateChecker.release(fromGitHub: Data(api.utf8))
        check(release?.version == "0.3" && release?.download.lastPathComponent == "Dictum-0.3.dmg", "the newest GitHub release and its disk image")
        check(UpdateChecker.release(fromGitHub: Data(#"{"tag_name":"v1","assets":[]}"#.utf8)) == nil, "a release without a disk image is no update")
        check(UpdateChecker.mayInstallQuietly(autoInstall: true, dictumIdle: true, secondsSinceInput: 400)
              && !UpdateChecker.mayInstallQuietly(autoInstall: true, dictumIdle: true, secondsSinceInput: 30)
              && !UpdateChecker.mayInstallQuietly(autoInstall: true, dictumIdle: false, secondsSinceInput: 4_000)
              && !UpdateChecker.mayInstallQuietly(autoInstall: false, dictumIdle: true, secondsSinceInput: 4_000),
              "an update installs by itself only while the Mac and Dictum are idle")
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        check(UpdateChecker.isCheckDue(now: now, lastCheck: nil, minimumGap: 6 * 3_600)
              && UpdateChecker.isCheckDue(now: now, lastCheck: now.addingTimeInterval(-7 * 3_600), minimumGap: 6 * 3_600)
              && !UpdateChecker.isCheckDue(now: now, lastCheck: now.addingTimeInterval(-5 * 3_600), minimumGap: 6 * 3_600),
              "a regular update check is due once the last one is 6 hours old")
        check(!UpdateChecker.isCheckDue(now: now, lastCheck: now.addingTimeInterval(-300), minimumGap: 0)
              && !UpdateChecker.isCheckDue(now: now, lastCheck: now.addingTimeInterval(-599), minimumGap: 60)
              && UpdateChecker.isCheckDue(now: now, lastCheck: now.addingTimeInterval(-600), minimumGap: 60),
              "automatic update checks never come closer than 10 minutes (shared GitHub rate limit)")
        check(UpdateChecker.isCheckDue(now: now, lastCheck: now.addingTimeInterval(3_600), minimumGap: 6 * 3_600),
              "a last check dated in the future (clock set back) does not block checks")
        func update(_ version: String) -> UpdateChecker.Release {
            UpdateChecker.Release(version: version, notes: "", download: URL(string: "https://example.com/\(version).dmg")!, page: nil)
        }
        check(UpdateChecker.releaseToInstall(given: update("0.7"), fresh: update("0.9"), current: "0.6")?.version == "0.9",
              "install takes a newer release published since the check")
        check(UpdateChecker.releaseToInstall(given: update("0.7"), fresh: nil, current: "0.6")?.version == "0.7",
              "install falls back to the found release when GitHub does not answer")
        check(UpdateChecker.releaseToInstall(given: update("0.7"), fresh: update("0.7"), current: "0.6")?.version == "0.7",
              "install keeps the found release when GitHub has nothing newer")
        check(UpdateChecker.releaseToInstall(given: update("0.8"), fresh: update("0.7"), current: "0.6")?.version == "0.7",
              "a release GitHub no longer lists as latest (pulled) is not installed when GitHub answers")
        check(!UpdateChecker.reachedGitHub(URLError(.notConnectedToInternet))
              && !UpdateChecker.reachedGitHub(URLError(.cannotFindHost))
              && UpdateChecker.reachedGitHub(URLError(.badServerResponse))
              && UpdateChecker.reachedGitHub(NSError(domain: "DictumUpdate", code: 403)),
              "an offline update request does not count toward the 10-minute gap")
        check(UpdateChecker.releaseToInstall(given: update("0.7"), fresh: update("0.6"), current: "0.6") == nil
              && UpdateChecker.releaseToInstall(given: update("0.6"), fresh: nil, current: "0.6") == nil,
              "install stops when nothing is newer than the running app")
        var pull = OllamaConnector.PullProgress()
        pull.add(#"{"status":"pulling manifest"}"#)
        pull.add(#"{"status":"pulling aa","digest":"aa","total":300,"completed":150}"#)
        pull.add(#"{"status":"pulling bb","digest":"bb","total":100,"completed":0}"#)
        check(near(pull.fraction, 0.375, 1e-9) && !pull.finished, "model download progress over all layers")
        pull.add(#"{"status":"success"}"#)
        check(pull.finished, "model download finished")
        var failed = OllamaConnector.PullProgress()
        failed.add(#"{"error":"pull model manifest: file does not exist"}"#)
        check(failed.error != nil, "a download error is reported")
    }

    static func calendarRules() {
        let ics = """
        BEGIN:VCALENDAR\r
        BEGIN:VEVENT\r
        UID:weekly\r
        SUMMARY:Atlas CRM - Marketing - weekly\r
         meeting\r
        DTSTART;TZID=Central Europe Standard Time:20261104T143000\r
        DTEND;TZID=Central Europe Standard Time:20261104T153000\r
        RRULE:FREQ=WEEKLY;INTERVAL=1;BYDAY=WE;UNTIL=20261231T000000Z\r
        EXDATE;TZID=Central Europe Standard Time:20261118T143000\r
        X-MICROSOFT-SKYPETEAMSMEETINGURL:https://teams.microsoft.com/l/meetup-join/abc\r
        END:VEVENT\r
        BEGIN:VEVENT\r
        UID:weekly\r
        RECURRENCE-ID;TZID=Central Europe Standard Time:20261125T143000\r
        SUMMARY:Atlas CRM - Marketing - weekly meeting\r
        DTSTART;TZID=Central Europe Standard Time:20261125T150000\r
        DTEND;TZID=Central Europe Standard Time:20261125T160000\r
        END:VEVENT\r
        BEGIN:VEVENT\r
        UID:single\r
        SUMMARY:Black Friday\\, kontrola journey\r
        DTSTART:20261126T161000Z\r
        DTEND:20261126T170000Z\r
        END:VEVENT\r
        BEGIN:VEVENT\r
        UID:allday\r
        SUMMARY:Dovolená\r
        DTSTART;VALUE=DATE:20261127\r
        DTEND;VALUE=DATE:20261128\r
        END:VEVENT\r
        END:VCALENDAR\r
        """
        let prague = TimeZone(identifier: "Europe/Prague")!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = prague
        func at(_ day: Int, _ hour: Int, _ minute: Int) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour, minute: minute))!
        }
        let events = ICSCalendar.events(in: ics, from: at(1, 0, 0), to: at(30, 0, 0))
        let weekly = events.filter { $0.title.hasPrefix("Atlas CRM") }.map(\.start)
        check(weekly == [at(4, 14, 30), at(11, 14, 30), at(25, 15, 0)],
              "a weekly Outlook series: folded subject, Windows time zone, an excluded and a moved occurrence")
        check(events.first { $0.title.hasPrefix("Atlas CRM") }?.isOnline == true, "the Teams link of an Outlook event")
        check(events.contains { $0.title == "Black Friday, kontrola journey" && $0.start == at(26, 17, 10) }, "a single event in UTC, escaped comma")
        check(!events.contains { $0.title == "Dovolená" }, "all-day events are left out")
        check(ICSCalendar.normalizedURL("webcal://outlook.office365.com/owa/calendar/x/calendar.ics")?.scheme == "https"
              && ICSCalendar.normalizedURL("not a link") == nil, "webcal links are read over https")
        check(ICSCalendar.expand(rule: "FREQ=MONTHLY;BYDAY=-1FR;COUNT=2", start: at(27, 9, 0), until: at(30, 0, 0).addingTimeInterval(86_400 * 40))
              .map { calendar.component(.day, from: $0) } == [27, 25], "the last Friday of each month")

        // Which event names a recording.
        let call = [CalendarEvent(id: "a", title: "Kontrola journey", start: at(26, 17, 0), end: at(26, 18, 0), isOnline: true, joinURL: nil),
                    CalendarEvent(id: "b", title: "Focus time", start: at(26, 13, 0), end: at(26, 18, 0), isOnline: false, joinURL: nil)]
        check(MeetingTitles.calendarEvent(forRecordingAt: at(26, 17, 3), teamsTitle: "Meeting in Campaigns", in: call)?.title == "Kontrola journey",
              "a recording at the start of a calendar meeting takes its subject")
        check(MeetingTitles.calendarEvent(forRecordingAt: at(26, 15, 20), teamsTitle: "Bílý, Roman", in: call) == nil,
              "a call of its own in the middle of a blocked afternoon keeps its own name")
        check(MeetingTitles.calendarEvent(forRecordingAt: at(26, 17, 40), teamsTitle: "Kontrola journey", in: call)?.id == "a",
              "a late join still matches the event with the same subject")
        check(MeetingTitles.people(in: "Kampaň, Roman", known: ["Roman Bílý"]).isEmpty, "a topic with one name in it is no list of people")
        let busy = [CalendarEvent(id: "x", title: "Busy", start: at(26, 17, 0), end: at(26, 18, 0), isOnline: false, joinURL: nil)]
        check(MeetingTitles.calendarEvent(forRecordingAt: at(26, 17, 2), teamsTitle: nil, in: busy) == nil,
              "a free/busy calendar (\"Busy\") names no meeting")
        check(MeetingTitles.isFileTitle("Meeting in Campaigns", of: URL(fileURLWithPath: "/x/schuzka-2026-11-26_17-12 Meeting in Campaigns.md"))
              && MeetingTitles.isFileTitle("A/B: test", of: URL(fileURLWithPath: "/x/schuzka-2026-11-26_17-12-05 A-B- test.md")),
              "the name the file started with, made safe, imported files with seconds too")
    }

    static func summaryInput() {
        var transcript = "# Test · 1. 12. 2026 10:00\n\n"
        transcript += "**Já** _00:01_: Ahoj, tak dneska projdeme kampaň na Black Friday.\n\n"
        transcript += "**Já** _00:05_: Rozesílka půjde v úterý ráno.\n\n"
        for i in 0..<6 { transcript += "**Ostatní** _00:1\(i)_: Mm-hmm, cool.\n\n" }
        transcript += "**Ostatní** _00:20_: This is a cool camera.\n\n"
        transcript += "**Host 1** _00:30_: Já bych tam dal ještě kontrolu, jestli už mají přístup, než to pustíme.\n\n"
        transcript += "**Host 1** _00:40_: Jo.\n\n"
        let lines = MeetingSummarizer.modelLines(transcript)
        check(lines.first == "Já: Ahoj, tak dneska projdeme kampaň na Black Friday. Rozesílka půjde v úterý ráno.",
              "one speaker's lines in a row are joined for the model")
        check(!lines.contains { $0.hasPrefix("Ostatní") }, "crumbs of a voiceless label do not reach the model")
        check(lines.contains { $0.hasPrefix("Host 1: Já bych tam dal") } && !lines.contains { $0.hasSuffix("Jo.") },
              "a generic voice keeps its sentences, not its one-word replies")
        check(OllamaConnector.summarySinglePassLimit > OllamaConnector.summaryChunkLimit, "a meeting that fits goes in one request")
    }

    static func meetingTitleRules() {
        let known = ["Roman Bílý", "Simona Horáková", "Jan Šebek"]
        check(MeetingTitles.people(in: "Bílý, Roman", known: known) == ["Roman Bílý"], "a 1:1 Teams name is its person")
        check(MeetingTitles.people(in: "Bílý, Roman, Jan Šebek, Horakova, Simona", known: known).count == 3, "a group Teams name lists its people")
        check(MeetingTitles.people(in: "Black Friday", known: known).isEmpty && MeetingTitles.people(in: "Atlas CRM - Marketing - weekly meeting", known: known).isEmpty,
              "a topic is no list of people")
        check(MeetingTitles.channel(of: "Meeting in Campaigns") == "Campaigns", "a channel meeting")
        check(MeetingTitles.compose(topic: "Black Friday push", original: "Bílý, Roman", known: known) == "Black Friday push – Roman Bílý"
              && MeetingTitles.compose(topic: "Kontrola journey", original: "Meeting in Campaigns", known: known) == "Kontrola journey (Campaigns)"
              && MeetingTitles.compose(topic: "Šablony", original: "Bílý, Roman, Jan Šebek", known: known) == "Šablony",
              "a topic keeps the one other person or the channel")
        let evidence = MeetingSummarizer.Evidence(lines: [("Já", "pošlu to do SFMC, journey pro Black Friday"), ("Host 1", "a APP4 taky")],
                                                  participants: [], notes: "", userName: "Jiří Novák")
        check(MeetingTitles.clean("\"Black Friday Journey A Push Notifikace.\"", evidence: evidence, people: known) == "Black Friday journey a push notifikace",
              "a model name in sentence case, names kept")
        check(MeetingTitles.clean("ACME TARIFY A NOVÉ CRM", evidence: evidence, people: known)?.hasPrefix("ACME tarify") == true
              || MeetingTitles.clean("ACME TARIFY A NOVÉ CRM", evidence: evidence, people: known)?.contains("Tarify") == false,
              "shouted words are made normal")
        check(MeetingTitles.clean("Optimalizace a aktualizace", evidence: evidence, people: known) == nil, "a vague name is refused")
        check(MeetingTitles.clean("Roman Bílý: APP4 notifikace", evidence: evidence, people: known)?.contains("Roman") == false, "people's names are left out")
        let start = Date(timeIntervalSince1970: 1_000_000)
        let dir = URL(fileURLWithPath: "/tmp")
        let typed = dir.appendingPathComponent("schuzka-2026-11-19_15-08.md")
        let made = dir.appendingPathComponent("schuzka-2026-11-27_09-30.md")
        let teams = dir.appendingPathComponent("schuzka-2026-11-27_15-01 Bílý, Roman.md")
        let old = dir.appendingPathComponent("schuzka-2026-11-10_10-00.md")
        let origins = MeetingTitles.migratedOrigins(meetings: [(typed, start + 10, "Moje jméno"), (made, start + 10, "Špatné CTA"),
                                                               (teams, start + 10, "Bílý, Roman"), (old, start - 10, "Něco")],
                                                    log: "2026-11-20 09:19:13.542 [přejmenování] schuzka-2026-11-19_15-08.md", logStart: start)
        check(origins[typed]?.source == .user && origins[made]?.source == .transcript && origins[teams] == nil && origins[old] == nil,
              "older names: typed ones stay the user's, generated ones may be replaced, Teams names and names before the log are left")
    }

    static func meetingLanguageRules() {
        let czech = (0..<25).map { "Tak to je dobrý, pošlu ti to zítra číslo \($0)." }
        let english = (0..<25).map { "I think we should send the campaign on Monday \($0)." }
        check(MeetingLanguage.decide(czech) == "cs", "a meeting of Czech lines is Czech")
        check(MeetingLanguage.decide(english) == nil, "an English meeting stays auto")
        check(MeetingLanguage.decide(Array(czech.prefix(10))) == nil, "too few lines decide nothing")
        check(MeetingLanguage.decide(czech + Array(english.prefix(8))) == nil, "a mixed meeting (24 % English) stays auto")
        check(MeetingLanguage.decideLive(czech + czech, elapsed: 300) == nil && MeetingLanguage.decideLive(czech + czech, elapsed: 700) == "cs",
              "while recording, Czech is decided after 10 minutes")
        check(MeetingLanguage.isCzech("No tak jo, ale ne") && !MeetingLanguage.isCzech("so do it to me"), "Czech words without English ones")
        check(MeetingLanguage.isEnglish("I love you all.") && !MeetingLanguage.isEnglish("Já jsem to poslal"), "English lines")
        check(MeetingLanguage.hasCzechSign("Jo.") && MeetingLanguage.hasCzechSign("Dobře.") && !MeetingLanguage.hasCzechSign("Yeah."),
              "a one-word Czech reply shows Czech")
        check(MeetingLanguage.prefersMeetingLanguage(auto: -0.66, meeting: -0.33, meetingEmpty: false)
              && !MeetingLanguage.prefersMeetingLanguage(auto: -0.37, meeting: -0.63, meetingEmpty: false)
              && !MeetingLanguage.prefersMeetingLanguage(auto: -0.9, meeting: -0.2, meetingEmpty: true),
              "the Czech decode wins unless clearly less likely or empty")

        // Cleanup of a Czech meeting: junk under voiceless labels goes, real speakers keep their English.
        var lines = (0..<24).map { "**\($0 % 2 == 0 ? "Já" : "Host 1")** _00:\(String(format: "%02d", $0))_: Tak to je dobrý, pošlu ti to zítra." }
        lines += ["**Ostatní** _01:00_: I love you all.", "**Ostatní** _01:05_: Jo.",
                  "**Host 1** _01:10_: Release notes, version two.",
                  "**Ostatní** _01:20_: Click on the profile tab and select the settings option now."]
        let cleaned = TranscriptCleanup.clean(lines.joined(separator: "\n\n")).text
        check(!cleaned.contains("I love you all"), "a short English hallucination under Ostatní goes in a Czech meeting")
        check(cleaned.contains("Ostatní** _01:05_: Jo."), "a short Czech reply under Ostatní stays")
        check(cleaned.contains("Release notes"), "English of a real speaker stays")
        check(cleaned.contains("Click on the profile tab"), "a long English line stays (can be read out)")
        let englishMeeting = english.enumerated().map { "**Host 1** _00:\(String(format: "%02d", $0.offset))_: \($0.element)" }
            + ["**Ostatní** _01:00_: Right, makes sense."]
        check(TranscriptCleanup.clean(englishMeeting.joined(separator: "\n\n")).text.contains("Right, makes sense"),
              "an English meeting keeps short English lines")
        let junk = TranscriptCleanup.junkLabels([("Osoba 1", "Good night."), ("Osoba 1", "I'm sorry."), ("Osoba 1", "Jo."),
                                                ("Host 2", "Jasně."), ("Host 2", "Dobře, pošlu."), ("Host 2", "Okay.")])
        check(junk.contains("Osoba 1") && !junk.contains("Host 2") && junk.contains("Ostatní"), "junk labels by their Czech share")

        // The loudspeakers on the microphone and naming older meetings.
        let remote = [unit([1, 0, 0, 0]), unit([0, 1, 0, 0])]
        check(Notetaker.remoteLikeness(unit([0.75, 0.66, 0, 0]), remote) >= Notetaker.bleedSimilarity, "a mic voice like a remote one is the loudspeakers")
        check(Notetaker.remoteLikeness(unit([0.3, 0.2, 0.93, 0]), remote) < Notetaker.remoteLikeSimilarity, "a person in the room is not")
        let simona = SpeakerProfile(name: "Simona Horáková", embedding: unit([0, 1, 0, 0]), seconds: 300)
        let roman = SpeakerProfile(name: "Roman Bílý", embedding: unit([1, 0, 0, 0]), seconds: 600)
        let me = VoiceProfile(embedding: unit([0, 0, 1, 0]), seconds: 600)
        let samples = [SpeakerSample(label: "Host 2", embedding: unit([0.1, 0.95, 0, 0.2]), seconds: 780),
                       SpeakerSample(label: "Host 1", embedding: unit([0.5, 0.4, 0.3, 0.7]), seconds: 140),
                       SpeakerSample(label: "Osoba 2", embedding: unit([0, 1, 0, 0]), seconds: 90)]
        let renames = SpeakerLearning.retroNames(samples: samples, present: ["Host 1", "Host 2", "Osoba 2"], profiles: [simona, roman], user: me)
        check(renames.count == 1 && renames[0].from == "Host 2" && renames[0].into == "Simona Horáková",
              "an older meeting's remote voice gets a saved name; unsure and microphone voices do not")
        check(SpeakerLearning.retroNames(samples: samples, present: ["Host 1"], profiles: [simona, roman], user: me).isEmpty,
              "labels no longer in the transcript are not renamed")
        // One person split at 0.7455 (2026-11-26) merges; different people do not.
        let a = unit([1, 0, 0, 0]), b: [Float] = { let c: Float = 0.7455; return [c, (1 - c * c).squareRoot(), 0, 0] }()
        check(SpeakerUnify.sameVoicePairs([SpeakerSample(label: "Host 4", embedding: b, seconds: 52),
                                           SpeakerSample(label: "Host 5", embedding: a, seconds: 639)], threshold: SpeakerUnify.autoThreshold).count == 1,
              "a split voice at 0.7455 merges")
        let c: [Float] = { let x: Float = 0.56; return [x, (1 - x * x).squareRoot(), 0, 0] }()
        check(SpeakerUnify.sameVoicePairs([SpeakerSample(label: "Host 4", embedding: c, seconds: 52),
                                           SpeakerSample(label: "Host 5", embedding: a, seconds: 639)], threshold: SpeakerUnify.autoThreshold).isEmpty,
              "two different people (0.56) are not merged")
    }

    static func unit(_ v: [Float]) -> [Float] {
        let n = v.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return v.map { $0 / n }
    }

    static func transcriptParsing() {
        let md = """
        # Schůzka · 10. 11. 2026 13:32

        **Já** _00:12_: Ahoj, tady Jiří.

        **Osoba 1** _01:20_: Čau, já jsem Anna.
        """
        let entries = AppModel.parse(md)
        check(entries.count == 2, "transcript parses two lines")
        check(entries.first?.speaker == "Já" && entries.first?.time == "00:12", "first line speaker and time")
        check(entries.last?.speaker == "Osoba 1" && entries.last?.text == "Čau, já jsem Anna.", "named speaker line text")
    }

    static func sidecarNames() {
        let transcript = URL(fileURLWithPath: "/tmp/schuzka-2026-11-10_09-07.md")
        check(Notetaker.audioURL(for: transcript).lastPathComponent == "schuzka-2026-11-10_09-07.wav", "audio file name")
        check(AppModel.summaryURL(for: transcript).lastPathComponent == "schuzka-2026-11-10_09-07.summary.txt", "summary file name")
        check(AppModel.notesURL(for: transcript).lastPathComponent == "schuzka-2026-11-10_09-07.notes.txt", "notes file name")
        check(SpeakerSample.sidecarURL(for: transcript).lastPathComponent == "schuzka-2026-11-10_09-07.speakers.json", "speakers file name")
    }

    static func teamsTitles() {
        let mail = "user@example.com"
        // Classic Teams: prefix rule.
        check(TeamsDetector.isMeetingTitle("Meeting with Jan | Microsoft Teams"), "English meeting title detected")
        check(TeamsDetector.isMeetingTitle("Schůzka | Microsoft Teams"), "Czech meeting title detected")
        check(!TeamsDetector.isMeetingTitle("Chat | Kristýna Marková | Acme"), "chat window is not a meeting")
        check(!TeamsDetector.isMeetingTitle("Callum | Microsoft Teams"), "name starting with 'call' is not a meeting")
        check(!TeamsDetector.isMeetingTitle("Message HUB komunikace - Parking app a Fuel"), "classic Teams keeps the prefix rule only")
        // New Teams window kinds, from real titles (2026-11-18 … 11-23).
        check(TeamsDetector.classify("Meeting join | Marketing sync | Acme Group | \(mail)") == .join("Marketing sync"), "join window gives the meeting name")
        check(TeamsDetector.classify("Meeting compact view | Marketing sync | Acme Group | \(mail)") == .compact("Marketing sync"), "compact view gives the meeting name")
        check(TeamsDetector.classify("Meeting compact view | mhub") == .compact("mhub"), "compact view without account")
        check(TeamsDetector.classify("Sharing control bar | Acme | \(mail)") == .sharingBar, "sharing bar is a call sign")
        check(TeamsDetector.classify("Marketing sync | Acme Group | \(mail)") == .plain("Marketing sync"), "meeting window: name without org and e-mail")
        check(TeamsDetector.classify("Kateřina Šimková | Acme | \(mail)") == .plain("Kateřina Šimková"), "popped-out chat looks the same (plain)")
        check(TeamsDetector.classify("Message HUB komunikace - Parking app a Fuel") == .plain("Message HUB komunikace - Parking app a Fuel"), "call window without e-mail is plain")
        check(TeamsDetector.classify("Chat | #Kampaně | Acme | \(mail)") == .mainView, "main window chat view")
        check(TeamsDetector.classify("Calendar | Acme | \(mail)") == .mainView, "calendar is not a call")
        check(TeamsDetector.classify("Activity | Canceled: OptiMarketing | Weekly catch-up | Acme | \(mail)") == .mainView, "activity view is not a call")
        check(TeamsDetector.classify("Search | Microsoft Teams") == .mainView, "search window is not a call (false start 2026-11-20)")
        check(TeamsDetector.classify("Chat | \(mail)") == .mainView, "chat with e-mail only")
        check(TeamsDetector.classify("New Message | Acme | \(mail)") == .mainView, "compose window is not a call")
        check(TeamsDetector.classify("Settings | Acme | \(mail)") == .mainView, "settings (mic test) is not a call")
        check(TeamsDetector.classify("teams.microsoft.com/v2/") == .ignored, "loading window is not a call (false start 2026-11-19)")
        check(TeamsDetector.classify("Microsoft Teams") == .ignored && TeamsDetector.classify("") == .ignored && TeamsDetector.classify("Window") == .ignored, "splash, empty and generic windows are ignored")
        check(TeamsDetector.cleanTitle("Meeting with Jan | Microsoft Teams") == "Meeting with Jan", "app suffix is dropped")
        check(TeamsDetector.cleanTitle("Marketing sync | Acme Group | \(mail)") == "Marketing sync", "account is dropped from the name")
        // Call controls (labels from the compact view tree, 2026-11-23).
        check(TeamsDetector.isCallControlLabel("Leave") && TeamsDetector.isCallControlLabel("Leave (⌘ ⇧ H)"), "Leave button is a call control")
        check(TeamsDetector.isCallControlLabel("Meeting controls") && TeamsDetector.isCallControlLabel("Calling controls"), "call toolbar is a call control")
        check(TeamsDetector.isCallControlLabel("Opustit") && TeamsDetector.isCallControlLabel("Zavěsit"), "Czech Leave / hang up")
        check(!TeamsDetector.isCallControlLabel("Leave a message") && !TeamsDetector.isCallControlLabel("Audio call") && !TeamsDetector.isCallControlLabel("More call options"), "chat buttons are not call controls")
        check(TeamsDetector.isJoinNowLabel("Join now") && !TeamsDetector.isJoinNowLabel("Join"), "pre-join button")
    }

    static func teamsTracker() {
        typealias O = TeamsDetector.Observed
        let mail = "a@b.cz"
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }
        let join = O(title: "Meeting join | Marketing sync | Acme | \(mail)", controls: .unknown)
        let lobby = O(title: "Meeting join | Marketing sync | Acme | \(mail)", controls: .preJoin)
        let meeting = O(title: "Marketing sync | Acme | \(mail)", controls: .unknown)
        let meetingLeave = O(title: "Marketing sync | Acme | \(mail)", controls: .inCall)
        let compact = O(title: "Meeting compact view | Marketing sync | Acme | \(mail)", controls: .unknown)
        let chat = O(title: "Kateřina Šimková | Acme | \(mail)", controls: .chat)
        let main = O(title: "Chat | Kristýna Marková | Acme | \(mail)", controls: .unknown)
        let stale = O(title: "Kampaně - regular status meeting | Acme | \(mail)", controls: .unknown)

        // 2026-11-23: join seen for one check, then the meeting window with the mic on.
        var t = TeamsDetector.Tracker()
        check(t.update([join, main, chat], micActive: true, now: at(0)) == nil, "join window alone does not start")
        check(t.update([meeting, main, chat], micActive: true, now: at(5)) == nil, "meeting window + mic: first check waits")
        check(t.update([meeting, main, chat], micActive: true, now: at(10)) == "Marketing sync", "meeting window + mic: second check starts, named after the meeting")
        check(t.callTitles == [meeting.title], "only the meeting window is the call window")
        check(t.update([meeting, main, chat], micActive: true, now: at(600)) == "Marketing sync", "call holds while the meeting window and mic stay")
        check(t.update([main, chat], micActive: false, now: at(900)) == "Marketing sync", "one check without a sign does not end the call")
        check(t.update([main, chat], micActive: false, now: at(905)) == nil, "meeting window closed + mic off for two checks ends the call")

        // Leave button: at once, also without a join seen (Dictum started during the call).
        t = TeamsDetector.Tracker()
        check(t.update([meetingLeave, chat], micActive: false, now: at(0)) == "Marketing sync", "Leave button starts at once")
        // Compact view: at once.
        t = TeamsDetector.Tracker()
        check(t.update([compact, meeting], micActive: nil, now: at(0)) == "Marketing sync", "compact view starts at once with the meeting name")

        // Pre-join screen with the mic preview on: no call.
        t = TeamsDetector.Tracker()
        check(t.update([lobby], micActive: true, now: at(0)) == nil && t.update([lobby], micActive: true, now: at(5)) == nil, "pre-join screen is not a call")

        // Mic test / voice message: mic on, chats only, nothing remembered.
        t = TeamsDetector.Tracker()
        _ = t.update([main, chat], micActive: true, now: at(0))
        check(t.update([main, chat], micActive: true, now: at(5)) == nil, "mic on without a call window is not a call")

        // Leftover window with the meeting name (Teams keeps it for days) and the mic off: no call.
        t = TeamsDetector.Tracker()
        _ = t.update([stale, main], micActive: false, now: at(0))
        check(t.update([stale, main], micActive: false, now: at(5)) == nil, "leftover meeting window without mic is not a call")
        // Popped-out chats with the mic on but without Leave: no call.
        t = TeamsDetector.Tracker()
        _ = t.update([chat, stale], micActive: true, now: at(0))
        check(t.update([chat, stale], micActive: true, now: at(5)) == nil, "popped-out chats with mic on are not a call")

        // Rejoin the same meeting while a leftover window with that name exists (2026-11-18 10:51).
        t = TeamsDetector.Tracker()
        let staleJoin = O(title: "Meeting join | Kampaně - regular status meeting | Acme | \(mail)", controls: .unknown)
        _ = t.update([staleJoin, stale], micActive: nil, now: at(0))
        _ = t.update([stale, stale], micActive: nil, now: at(5))
        check(t.update([stale, stale], micActive: nil, now: at(10)) == "Kampaně - regular status meeting", "without CoreAudio: a new window beyond the leftover counts")
        _ = t.update([stale], micActive: nil, now: at(900))
        check(t.update([stale], micActive: nil, now: at(905)) == nil, "back to the leftover only: call over")

        // After the call ends the name is forgotten: the leftover window does not restart it.
        t = TeamsDetector.Tracker()
        _ = t.update([join], micActive: true, now: at(0))
        _ = t.update([meeting], micActive: true, now: at(5))
        _ = t.update([meeting], micActive: true, now: at(10))
        _ = t.update([meeting], micActive: false, now: at(20))
        check(t.update([meeting], micActive: false, now: at(25)) == nil, "mic off with only the meeting window left ends the call")
        _ = t.update([meeting], micActive: true, now: at(30))
        check(t.update([meeting], micActive: true, now: at(40)) == nil, "leftover window + later mic (other app use) does not restart")

        // Pre-join with the mic preview while a leftover window with the same name is open (recurring meeting): no call.
        t = TeamsDetector.Tracker()
        let staleLobby = O(title: "Meeting join | Kampaně - regular status meeting | Acme | \(mail)", controls: .preJoin)
        _ = t.update([staleLobby, stale], micActive: true, now: at(0))
        check(t.update([staleLobby, stale], micActive: true, now: at(5)) == nil && t.update([staleLobby, stale], micActive: true, now: at(10)) == nil,
              "pre-join screen + mic preview + leftover window with the meeting name is not a call")

        // Microphone off (or released while muted): the join window turning into the meeting window still starts the call.
        t = TeamsDetector.Tracker()
        _ = t.update([join, main], micActive: false, now: at(0))
        _ = t.update([meeting, main], micActive: false, now: at(5))
        check(t.update([meeting, main], micActive: false, now: at(10)) == "Marketing sync", "fresh join + new meeting window starts without the mic")
        _ = t.update([meeting, main], micActive: false, now: at(15))
        check(t.update([meeting, main], micActive: false, now: at(20)) == nil, "without mic or call controls the call is not held")
        // … but not long after the join window, and not on the leftover count alone.
        t = TeamsDetector.Tracker()
        _ = t.update([join, main], micActive: false, now: at(0))
        _ = t.update([meeting, main], micActive: false, now: at(200))
        check(t.update([meeting, main], micActive: false, now: at(205)) == nil, "a meeting window long after the join window needs the mic")
        t = TeamsDetector.Tracker()
        _ = t.update([staleJoin, stale], micActive: false, now: at(0))
        _ = t.update([stale], micActive: false, now: at(5))
        check(t.update([stale], micActive: false, now: at(10)) == nil, "cancelled pre-join next to a leftover window is not a call")
        // A meeting chat popped out under the meeting's name (no Leave, read as a chat) blocks the weak sign without mic.
        t = TeamsDetector.Tracker()
        let meetingChat = O(title: "Marketing sync | Acme | \(mail)", controls: .chat)
        _ = t.update([join, main], micActive: false, now: at(0))
        _ = t.update([meetingChat, main], micActive: false, now: at(5))
        check(t.update([meetingChat, main], micActive: false, now: at(10)) == nil, "the meeting chat window alone is not the call")

        // The meeting window read before Teams draws its buttons (no Leave, no chat): still the call with the mic on.
        t = TeamsDetector.Tracker()
        let bare = O(title: "Marketing sync | Acme | \(mail)", controls: .none)
        _ = t.update([join, main], micActive: true, now: at(0))
        _ = t.update([bare, main], micActive: true, now: at(5))
        check(t.update([bare, main], micActive: true, now: at(10)) == "Marketing sync", "a meeting window without buttons yet is no veto")

        // 2026-11-20: the join window was never seen; the meeting window appeared with Teams on the microphone.
        t = TeamsDetector.Tracker()
        let mhub = O(title: "mhub – revize ptp komunikací | Acme | \(mail)", controls: .none)
        _ = t.update([main, chat, stale], micActive: false, now: at(0))
        _ = t.update([mhub, main, chat, stale], micActive: true, now: at(5))
        check(t.update([mhub, main, chat, stale], micActive: true, now: at(10)) == "mhub – revize ptp komunikací", "a new window with the mic on starts without a join window")
        // … but a chat popped out while Teams uses the microphone does not.
        t = TeamsDetector.Tracker()
        let newChat = O(title: "David Kovář | Acme | \(mail)", controls: .chat)
        _ = t.update([main, stale], micActive: true, now: at(0))
        _ = t.update([newChat, main, stale], micActive: true, now: at(5))
        check(t.update([newChat, main, stale], micActive: true, now: at(10)) == nil, "a chat popped out with the mic on is not a call")
        // … nor an old meeting window with an empty tree that reappears when Teams wakes up.
        t = TeamsDetector.Tracker()
        _ = t.update([main], micActive: true, now: at(0))
        _ = t.update([stale, main], micActive: true, now: at(5))
        check(t.update([stale, main], micActive: true, now: at(10)) == nil, "a reappearing window without a readable tree does not arm")
        // … and no window is new at the first check after a start of Dictum.
        t = TeamsDetector.Tracker()
        _ = t.update([stale, main], micActive: true, now: at(0))
        check(t.update([stale, main], micActive: true, now: at(5)) == nil, "windows open before the first check are not new")

        // Sharing bar keeps the current name.
        t = TeamsDetector.Tracker()
        _ = t.update([compact], micActive: nil, now: at(0))
        check(t.update([O(title: "Sharing control bar | Acme | \(mail)", controls: .unknown)], micActive: nil, now: at(5)) == "Marketing sync", "sharing bar keeps the call")

        // Which windows are walked.
        t = TeamsDetector.Tracker()
        check(!t.shouldScan(.plain("Kateřina Šimková"), micActive: false), "chats are not walked while the mic is off")
        check(t.shouldScan(.plain("Kateřina Šimková"), micActive: true), "with the mic on, plain windows are walked to find the call")
        check(t.shouldScan(.join("X"), micActive: false) && !t.shouldScan(.mainView, micActive: true), "join is walked, main window never")
    }

    static func gaugeArc() {
        let full = GaugeArc(fraction: 1).path(in: CGRect(x: 0, y: 0, width: 200, height: 100)).boundingRect
        check(abs(full.minX) < 0.5 && abs(full.maxX - 200) < 0.5 && abs(full.minY) < 0.5 && abs(full.maxY - 100) < 0.5,
              "full gauge spans the top half of its box")
        let half = GaugeArc(fraction: 0.5).path(in: CGRect(x: 0, y: 0, width: 200, height: 100)).boundingRect
        check(abs(half.minX) < 0.5 && abs(half.maxX - 100) < 0.5, "half gauge covers the left half only")
    }

    static func meetTitles() {
        func isMeetTab(_ title: String) -> Bool { title.range(of: MeetingDetector.meetTitle, options: .regularExpression) != nil }
        check(isMeetTab("Meet – abc-defg-hij"), "Google Meet call tab detected")
        check(isMeetTab("Meet - abc-defg-hij"), "Google Meet call tab with hyphen detected")
        check(!isMeetTab("Google Meet"), "Google Meet home page is not a call")
        check(!isMeetTab("Meet – "), "empty Meet title is not a call")
    }

    static func ruleSummary() {
        let md = """
        # Schůzka · test

        **Osoba 1** _00:10_: Rozhodli jsme, že pošlu podklady zítra.

        **Já** _00:40_: Dobře, domluvíme se na termínu příště.

        **Osoba 1** _01:20_: Počasí je hezké.

        **Já** _01:30_: Musím poslat zápis do pátku.

        **Osoba 1** _01:40_: Musíme to zkontrolovat hned.
        """
        let out = RuleSummarizer.make(transcript: md, notes: "Nezapomenout na Jana")
        check(out.contains("## Shrnutí") && out.contains("## Rozhodnutí") && out.contains("## Úkoly"), "rule summary has overview, decisions and tasks")
        check(out.contains("- **Já** – Musím poslat zápis do pátku. (termín: do pátku)"), "rule summary gives a task to the speaker who promises it, with a deadline")
        check(out.contains("- **Neurčeno** – Musíme to zkontrolovat hned."), "rule summary leaves the owner open when only the group is named")
        check(out.contains("**Osoba 1** (3 replik)") && out.contains("**Já** (2 replik)"), "rule summary counts speakers")
        let named = RuleSummarizer.make(transcript: md, notes: "", participants: ["Kristýna Marková"])
        check(named.contains("Účastníci z Teams: **Kristýna Marková**"), "rule summary lists the Teams participants")
        check(out.contains("**Osoba 1** 00:10: Rozhodli jsme"), "rule summary picks a decision line")
        check(out.contains("Nezapomenout na Jana"), "rule summary keeps user notes")
    }

    static func meetingNames() {
        let multi = AppModel.headingParts("# Microsoft · Google · Právě · 16. 11. 2026 15:36")
        check(multi?.name == "Microsoft · Google · Právě" && multi?.date == "16. 11. 2026 15:36",
              "a name may contain the separator; the date is after the last one")
        check(AppModel.headingParts("# Schůzka 8. 11. 2026 19:52")?.date == nil, "a heading without a date is all name")
        let start = Date(timeIntervalSince1970: 1_763_000_000)
        let renamed = AppModel.renamedTranscript("# Microsoft · Google · 16. 11. 2026 15:36\n\n**Já** _00:01_: a\n",
                                                 to: "Plán kampaně", start: start)
        check(renamed.hasPrefix("# Plán kampaně · 16. 11. 2026 15:36\n\n**Já**"), "rename keeps the date and the lines")
        let noDate = AppModel.renamedTranscript("# Schůzka 8. 11. 2026 19:52\n\n**Já** _00:01_: a\n", to: "Test", start: start)
        check(noDate.hasPrefix("# Test · ") && noDate.contains("**Já** _00:01_: a"), "a heading without a date can be renamed")
        let noHeading = AppModel.renamedTranscript("**Já** _00:01_: a\n", to: "Test", start: start)
        check(noHeading.hasPrefix("# Test · ") && noHeading.contains("**Já** _00:01_: a"), "a file without a heading gets one")
        check(MeetingSummarizer.cleanTitle("„Test názvu.“\nDruhý řádek") == "Test názvu", "name cleanup keeps first line, drops quotes")
        check(MeetingSummarizer.cleanTitle("   ") == nil, "empty name is rejected")
        let md = "**Osoba 1** _00:10_: Dneska budeme řešit eshop a newsletter, eshop je priorita.\n**Já** _00:20_: Souhlasím, newsletter pošlu zítra."
        let name = RuleSummarizer.title(transcript: md) ?? ""
        check(name.contains(" · ") && name.contains("Eshop"), "rule-based name uses frequent topic words")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-selftest-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: file) }
        try? "# Eshop · 10. 11. 2026 13:32\n\n**Já** _00:10_: text\n".write(to: file, atomically: true, encoding: .utf8)
        check(AppModel.headingTitle(of: file) == "Eshop", "heading name is read back")
        try? "# Schůzka · 10. 11. 2026 13:32\n\n**Já** _00:10_: text\n".write(to: file, atomically: true, encoding: .utf8)
        check(AppModel.headingTitle(of: file) == nil, "default heading means no custom name")
    }

    static func bundledFonts() {
        let families = NSFontManager.shared.availableFontFamilies
        check(families.contains("Geist"), "Geist font is registered")
        check(families.contains("Inter"), "Inter font is registered")
        let bold = NSFontManager.shared.font(withFamily: "Geist", traits: .boldFontMask, weight: 9, size: 20)
        check(bold != nil, "Geist has a bold face")
    }

    /// Phone on speaker next to the Mac: both voices on the microphone, a silent system channel (2026-12-03).
    static func micOnlyVoices() {
        // A tone at a given level in dB (RMS) standing in for a voice.
        func voice(_ seconds: Double, db: Float) -> [Float] {
            let amplitude = Float(pow(10, Double(db) / 20)) * Float(2).squareRoot()
            return (0..<Int(seconds * 16_000)).map { amplitude * sin(Float($0) * 0.2) }
        }
        check(MicVoices.isSilent(silence(60)), "a system channel of zeros is silent")
        check(MicVoices.isSilent((0..<(60 * 16_000)).map { 0.0003 * sin(Float($0) * 0.7) }), "−88 dB noise on the system channel is silent")
        check(!MicVoices.isSilent(silence(30) + voice(5, db: -30) + silence(25)), "a remote voice of 5 s in a minute is not silent")
        check(MicVoices.isSilent([]), "an empty system channel is silent")
        // A 60 min presentation where the other side asks one question: counted in blocks, not as a share of the meeting.
        check(!MicVoices.isSilent(silence(300) + voice(10, db: -30) + silence(290)), "10 s of remote speech in 10 min is not silent")
        check(MicVoices.isSilent(silence(30) + voice(1, db: -30) + silence(29)), "one click of 1 s on the system channel is still silent")

        // The level rule only among the voices around the stretch (2026-12-03 17:34: S3 spoke only in the last minutes).
        typealias T = SpeakerDiarizer.Turn
        let phoneTurns = [T(speaker: "S1", start: 0, end: 30), T(speaker: "S2", start: 30, end: 60),
                          T(speaker: "S1", start: 1_000, end: 1_030), T(speaker: "S2", start: 1_030, end: 1_060),
                          T(speaker: "S3", start: 2_400, end: 2_500)]
        let phoneLevels: [String: Float] = ["S1": -25, "S2": -37, "S3": -47]
        check(MicVoices.pickByLevel(-44, from: 1_100, to: 1_105, me: "S1", turns: phoneTurns, levels: phoneLevels) == .cluster("S2"),
              "a quiet stretch mid-call is the caller, not a voice heard only at the end")
        check(MicVoices.pickByLevel(-26, from: 1_100, to: 1_105, me: "S1", turns: phoneTurns, levels: phoneLevels) == .me,
              "a loud stretch is the user at the Mac")
        check(MicVoices.pickByLevel(-46, from: 2_450, to: 2_455, me: "S1", turns: phoneTurns + [T(speaker: "S2", start: 2_380, end: 2_400)],
                                    levels: phoneLevels) == .cluster("S3"),
              "with two other voices around, a stretch at one voice's level is that voice")
        check(MicVoices.pickByLevel(-42, from: 2_450, to: 2_455, me: "S1", turns: phoneTurns + [T(speaker: "S2", start: 2_380, end: 2_400)],
                                    levels: phoneLevels) == .unknown,
              "with two other voices around, a level between them is nobody's (no blind merge into the main voice)")
        check(MicVoices.pickByLevel(-44, from: 1_100, to: 1_105, me: nil, turns: phoneTurns, levels: phoneLevels) == nil
              && MicVoices.pickByLevel(-44, from: 1_500, to: 1_505, me: "S1", turns: phoneTurns, levels: phoneLevels) == nil,
              "without the user's voice, or with no other voice around, the level decides nothing")

        let level = MicVoices.speechLevel((silence(1) + voice(1, db: -26) + silence(1))[...]) ?? 0
        check(abs(level - -26) < 0.5, "speech level ignores the pauses around the speech")
        check(MicVoices.speechLevel(silence(2)[...]) == nil, "silence has no speech level")
        let turns = [SpeakerDiarizer.Turn(speaker: "S1", start: 0, end: 2), SpeakerDiarizer.Turn(speaker: "S2", start: 2, end: 4)]
        let levels = MicVoices.clusterLevels(voice(2, db: -25) + voice(2, db: -37), turns: turns)
        check(abs((levels["S1"] ?? 0) - -25) < 0.5 && abs((levels["S2"] ?? 0) - -37) < 0.5, "cluster levels follow their turns")

        let clusters: [String: [Float]] = ["S1": [1, 0, 0, 0], "S2": [0, 1, 0, 0], "S3": [0, 0, 1, 0]]
        let nearCaller: [Float] = [0.1, 0.78, 0.0, 0.62]   // 0.78 to S2
        let nearest = MicVoices.nearestCluster(nearCaller, in: clusters)
        check(nearest?.cluster == "S2" && (nearest?.similarity ?? 0) >= MicVoices.nearestSimilarity,
              "a stretch outside the turns joins the voice it is 0.78 like")
        let vague: [Float] = [0.3, 0.3, 0.3, 0.85]
        check((MicVoices.nearestCluster(vague, in: clusters)?.similarity ?? 1) < MicVoices.nearestSimilarity,
              "a stretch only 0.3 like any voice joins none")
        check(MicVoices.nearestCluster(nearCaller, in: clusters, excluding: ["S2"])?.cluster != "S2", "the loudspeakers are never the nearest voice")

        let nearMe: [Float] = [0.7, 0.4, 0.1, 0.58]
        check(MicVoices.staysMine(own: nearMe, similarity: 0.5, cluster: "S1", embeddings: clusters),
              "the user's cluster, a voice a little short of the profile and nearest to the user, stays Já")
        check(!MicVoices.staysMine(own: nearMe, similarity: 0.42, cluster: "S1", embeddings: clusters),
              "a colleague at 0.42 to the profile is not the user even in the user's cluster")
        check(!MicVoices.staysMine(own: nearCaller, similarity: 0.5, cluster: "S1", embeddings: clusters),
              "a voice nearer another cluster is that person, not the user")

        check(MicVoices.sideByLevel(-26, me: -25, other: -37) == .me, "−26 dB is the user at the Mac")
        check(MicVoices.sideByLevel(-38, me: -25, other: -37) == .other, "−38 dB is the phone's loudspeaker")
        check(MicVoices.sideByLevel(-31, me: -25, other: -37) == .previous, "halfway between keeps the previous speaker")
        check(MicVoices.sideByLevel(-30, me: -30, other: -33) == nil, "voices 3 dB apart cannot be told by level")

        check(MicVoices.isNoise(level: -55, quietest: -47), "a speechless stretch 8 dB below the quietest voice is noise")
        check(!MicVoices.isNoise(level: -45, quietest: -47), "a stretch at the level of a voice is kept")
        check(MicVoices.isNoise(level: nil, quietest: -47), "a stretch with no sound frame is noise")
        check(!MicVoices.isNoise(level: -60, quietest: nil), "without voice levels nothing is dropped")
    }

    /// A tone standing in for speech, and silence.
    private static func tone(_ seconds: Double) -> [Float] {
        (0..<Int(seconds * 16_000)).map { 0.3 * sin(Float($0) * 0.2) }
    }

    private static func silence(_ seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int(seconds * 16_000))
    }

    static func audioCuts() {
        // Live chunk: speech, a half-second pause, speech. The cut must fall into the pause.
        let buffer = tone(4) + silence(0.5) + tone(2)
        let cut = Notetaker.liveCut(buffer)
        check(cut > 4 * 16_000 && cut < Int(4.5 * 16_000), "live chunk ends inside the pause")
        check(Notetaker.liveCut(tone(5)) == 0, "unbroken speech under 12 s waits for a pause")
        check(Notetaker.liveCut(tone(2)) == 0, "under 3 s of audio is not cut yet")
        let forced = Notetaker.liveCut(tone(13))
        check(forced > 9 * 16_000 && forced <= 13 * 16_000, "13 s of unbroken speech is cut near the end")
        // A 100 ms dip (a consonant closure inside a word) is not a pause.
        check(Notetaker.liveCut(tone(4) + silence(0.1) + tone(2)) == 0, "a 100 ms dip is not taken for a pause")

        check(Notetaker.leadingSilence(silence(2) + tone(1)) == 2 * 16_000, "leading silence is measured")
        check(Notetaker.leadingSilence(tone(1)) == 0, "speech from the start has no leading silence")

        let long = tone(13) + silence(0.4) + tone(10)
        let point = Notetaker.cutPoint(long, from: 0, window: 15 * 16_000)
        check(point > 13 * 16_000 && point < Int(13.4 * 16_000), "refine window is cut in the pause before its end")
        check(Notetaker.cutPoint(tone(5), from: 0, window: 15 * 16_000) == 5 * 16_000, "short audio is one window")

        // A backlog of 70 s goes to Whisper in pieces of at most 25 s, each at a pause.
        let backlog = (0..<7).reduce([Float]()) { audio, _ in audio + tone(9.5) + silence(0.5) }
        let first = Notetaker.liveChunkEnd(backlog, final: false)
        check(first > 0 && first <= Notetaker.liveMaxChunk && first % (10 * 16_000) > Int(9.5 * 16_000),
              "a long backlog is cut at a pause within its first 25 s")
        check(Notetaker.liveChunkEnd(backlog, final: true) == first, "at stop a long rest also goes in bounded pieces")
        check(Notetaker.liveChunkEnd(tone(5), final: true) == 5 * 16_000 && Notetaker.liveChunkEnd(tone(5), final: false) == 0,
              "a short rest goes whole at stop and waits for a pause before")
    }

    static func refineUnits() {
        typealias Turn = SpeakerDiarizer.Turn
        let audio = tone(30)
        // Two turns of one cluster with a real pause stay apart; a 0.1 s gap is joined.
        let apart = Notetaker.units(audio, turns: [Turn(speaker: "A", start: 0, end: 5), Turn(speaker: "A", start: 5.8, end: 10)], minRMS: 0.005)
            .filter { $0.cluster == "A" }
        check(apart.count == 2, "turns of one cluster stay apart across a pause")
        let joined = Notetaker.units(audio, turns: [Turn(speaker: "A", start: 0, end: 5), Turn(speaker: "A", start: 5.1, end: 10)], minRMS: 0.005)
            .filter { $0.cluster == "A" }
        check(joined.count == 1, "turns that run on are joined")

        // Different speakers never share a unit, and units do not overlap.
        let mixed = Notetaker.units(audio, turns: [Turn(speaker: "A", start: 0, end: 5), Turn(speaker: "B", start: 5.1, end: 9)], minRMS: 0.005)
        let ordered = zip(mixed, mixed.dropFirst()).allSatisfy { $0.end <= $1.start }
        check(mixed.contains { $0.cluster == "A" } && mixed.contains { $0.cluster == "B" } && ordered, "speakers get separate, non-overlapping units")

        // Audible audio outside the turns is kept as a unit without a cluster; silence is not.
        let covered = Notetaker.units(audio, turns: [Turn(speaker: "A", start: 0, end: 5)], minRMS: 0.005)
        check(covered.contains { $0.cluster == nil && $0.start >= 5 * 16_000 }, "speech the clustering missed is still transcribed")
        let quiet = Notetaker.units(tone(5) + silence(10), turns: [Turn(speaker: "A", start: 0, end: 5)], minRMS: 0.005)
        check(!quiet.contains { $0.cluster == nil }, "silence outside the turns is skipped")

        // No turns at all: the whole source, in pieces of at most 15 s.
        let whole = Notetaker.units(audio, turns: [], minRMS: 0.005)
        check(whole.first?.start == 0 && whole.last?.end == audio.count && whole.allSatisfy { $0.end - $0.start <= 15 * 16_000 },
              "without clustering the whole audio is covered in windows of at most 15 s")
        let long = Notetaker.units(audio, turns: [Turn(speaker: "A", start: 0, end: 30)], minRMS: 0.005)
        check(long.count >= 2 && long.allSatisfy { $0.end - $0.start <= 15 * 16_000 }, "a long turn is split")
    }

    static func transcriptEditing() {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-selftest-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: file) }
        let original = "# Schůzka · 10. 11. 2026 13:32\n\n**Já** _00:10_: první\n\n**Osoba 1** _00:20_: druhá\n\n**Já** _100:05_: třetí\n\n"
        try? original.write(to: file, atomically: true, encoding: .utf8)
        var entries = AppModel.parse(original)
        check(entries.count == 3 && entries[2].time == "100:05" && entries[2].index == 2, "lines after 99 minutes are parsed and numbered")

        check(AppModel.rewriteLine(of: entries[1], in: file, with: "**Osoba 1** _00:20_: opravená"), "a line is rewritten")
        entries = AppModel.parse((try? String(contentsOf: file, encoding: .utf8)) ?? "")
        check(entries.map(\.text) == ["první", "opravená", "třetí"], "only the edited line changed")

        let stale = AppModel.TranscriptEntry(speaker: "Osoba 1", time: "00:20", text: "druhá", index: 1)
        check(!AppModel.rewriteLine(of: stale, in: file, with: "**X** _00:20_: přepsáno"), "a stale view cannot overwrite a changed line")

        check(AppModel.rewriteLine(of: entries[0], in: file, with: nil), "a line is deleted")
        let after = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        check(AppModel.parse(after).map(\.text) == ["opravená", "třetí"] && after.hasPrefix("# Schůzka"), "deleting keeps the heading and the other lines")

        let named = URL(fileURLWithPath: "/tmp/schuzka-2026-11-10_13-32 Eshop.md")
        let parts = AppModel.startDate(of: named).map { Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: $0) }
        check(parts?.year == 2026 && parts?.month == 11 && parts?.day == 10 && parts?.hour == 13 && parts?.minute == 32, "meeting start is read from the file name")
        check(AppModel.startDate(of: URL(fileURLWithPath: "/tmp/poznamky.md")) == nil, "other file names give no start date")
    }

    static func learningRules() {
        let words = LearnedVocabulary.specialWords(in: "Dneska s Honzou řešíme SFMC a nový iPhone. Prostě Q4 bude těžký, nevím.")
        check(words == ["Honzou", "SFMC", "iPhone", "Q4"], "only names and jargon are learned, not ordinary or sentence-initial words")

        check(Corrections.replaceWholeWord("skruszka", with: "zkouška", in: "Zítra je skruszka, ne skruszkadlo.") == "Zítra je zkouška, ne skruszkadlo.",
              "corrections replace whole words only")
        check(Corrections.replaceWholeWord("skruszka", with: "zkouška", in: "Skruszka. Pak skruszka.") == "Zkouška. Pak zkouška."
              && Corrections.replaceWholeWord("Jirko", with: "Jiří", in: "ahoj jirko") == "ahoj Jiří",
              "a capital at the start of a match is kept, a name keeps its own")
        let pairs = Corrections.learn(original: "pošli to Honzovy do pátku", edited: "pošli to Honzovi do pátku")
        check(pairs.count == 1 && pairs[0].from == "Honzovy" && pairs[0].to == "Honzovi", "an edit teaches the changed word")
        check(Corrections.learn(original: "jedna dva", edited: "úplně jiná věta tady").isEmpty, "a reworded sentence teaches nothing")
        check(Corrections.learn(original: "dnes přijde Petr", edited: "Petr přijde dnes").isEmpty
              && Corrections.learn(original: "takže to uděláme zítra", edited: "to uděláme zítra ráno").isEmpty,
              "a moved word teaches nothing")
        let twice = Corrections.learn(original: "Skruszka a skruszka", edited: "Zkouška a zkouška")
        check(twice.count == 1 && twice[0].to == "zkouška", "the same fix twice in one line is one pair, in lowercase")
        let start = Corrections.learn(original: "Skruszka začne v pět.", edited: "Zkouška začne v pět.")
        check(start.count == 1 && start[0].from == "skruszka" && start[0].to == "zkouška",
              "a fix at a sentence start is learned with a small first letter")
        check(Corrections.learn(original: "pošli mail zítra", edited: "pošli e-mail zítra").isEmpty,
              "a right word that holds the wrong one is not learned")
        check(Corrections.learn(original: "skruszka a skruszka", edited: "zkouška a zkoušky").isEmpty,
              "one wrong word fixed two ways teaches nothing")
        check(!Corrections.mayLearnQuietly(("Ollamy", "Ollamu"), isWord: { _ in false })
              && !Corrections.mayLearnQuietly(("skruszka", "zkouška"), isWord: { _ in false })
              && Corrections.mayLearnQuietly(("skruszka", "zkouška"), isWord: { $0 == "zkouška" }),
              "quietly only from a non-word to a word, never between forms of one word")
        let knownWords: Set<String> = ["byl", "byla", "to", "tom", "zkouška"]
        let isWord = { (word: String) in knownWords.contains(word.lowercased()) }
        var fixCounts: [String: Int] = [:]
        check(Corrections.noteRepeats([("skruszka", "zkouška"), ("skruszka", "zkouška"), ("byl", "byla")], in: &fixCounts,
                                      isWord: isWord).isEmpty && fixCounts.count == 2,
              "a first fix is only counted, once per save")
        let learnedNow = Corrections.noteRepeats([("Skruszka", "zkouška"), ("byl", "byla")], in: &fixCounts, isWord: isWord)
        check(learnedNow.count == 1 && learnedNow[0].to == "zkouška" && fixCounts.count == 1,
              "a misheard non-word is learned when the fix comes back; a grammar fix of a real word never quietly")
        fixCounts[Corrections.key(from: "skruszka", to: "zkouška")] = Corrections.refused
        check(Corrections.noteRepeats([("skruszka", "zkouška")], in: &fixCounts, isWord: isWord).isEmpty
              && Corrections.noteRepeats([("skruszka", "zkouška")], in: &fixCounts, isWord: isWord).isEmpty
              && fixCounts[Corrections.key(from: "skruszka", to: "zkouška")] == Corrections.refused,
              "a fix removed from Slovník is not learned again quietly")
        check(Corrections.isDictionaryWord("byla") && !Corrections.isDictionaryWord("skruszka"),
              "the system dictionaries tell words from misheard non-words")
        check(Corrections.isKnown(("SKRUSZKA", "Zkouška"), in: ["skruszka": "zkouška"])
              && !Corrections.isKnown(("skruszka", "zkoušká"), in: ["skruszka": "zkouška"]), "known fixes are not offered again")
        check(Corrections.adding([("Jana", "Jan")], to: ["jana": "Janka", "jan": "Jana", "x": "y"]) == ["Jana": "Jan", "x": "y"],
              "a learned fix replaces older entries for the word and drops the one that would undo it")

        check(Notetaker.isHallucination("Titulky vytvořil JohnyX"), "subtitle credits invented on silence are dropped")
        check(!Notetaker.isHallucination("Titulky k videu doplníme zítra"), "real sentences about subtitles are kept")
        check(Transcriber.stripSpecialTokens("<|0.00|> Ahoj<|1.20|>") == "Ahoj", "Whisper control tokens are removed")

        typealias Segment = Transcriber.Segment
        let sure = [Segment(start: 0, end: 1, text: "dobrý den", avgLogprob: -0.1, tokenCount: 4)]
        let unsure = [Segment(start: 0, end: 1, text: "dobrý den", avgLogprob: -0.9, tokenCount: 4)]
        check(Transcriber.confidence(sure) > Transcriber.confidence(unsure) && Transcriber.confidence([]) < Transcriber.confidence(unsure),
              "confidence ranks sure above unsure above empty")
    }

    static func teamsParticipants() {
        check(TeamsParticipants.personName(from: "Kristýna Marková") == "Kristýna Marková", "a two-word name is a participant")
        check(TeamsParticipants.personName(from: "Jiří Novák, video is on") == "Jiří Novák", "the status after a comma is dropped")
        check(TeamsParticipants.personName(from: "Tomáš Jelínek (You)") == "Tomáš Jelínek", "the marker after a bracket is dropped")
        check(TeamsParticipants.personName(from: "Chat") == nil, "a single interface word is not a name")
        check(TeamsParticipants.personName(from: "Raise hand") == nil, "interface actions are not names")
        check(TeamsParticipants.personName(from: "New Message") == nil, "interface labels are not names")
        check(TeamsParticipants.personName(from: "Profile Card") == nil, "the Teams person card is not a name")
        check(SpeakerNaming.isGeneric("Profile Card") && !SpeakerNaming.isGeneric("Jan Šebek"), "an interface label left as speaker counts as unnamed")
        let renamedSummary = AppModel.renamedSpeaker(in: "- **Osoba 3** – poslat\n- **Osoba 33 & Osoba 3** – data\nOsoba 3 navrhl…",
                                                     label: "Osoba 3", name: "Petra Malá")
        check(renamedSummary == "- **Petra Malá** – poslat\n- **Osoba 33 & Petra Malá** – data\nPetra Malá navrhl…",
              "naming a speaker renames it in the summary, not a longer label that starts the same")
        check(!AppModel.mentions("Osoba 3", in: "- **Osoba 33** – data") && AppModel.mentions("Osoba 33", in: "- **Osoba 33** – data"),
              "a summary mentions a speaker only by the whole label")
        check(TeamsParticipants.personName(from: "Parking app a Fuel") == nil, "a title of five words is not a name")
        check(TeamsParticipants.personName(from: "Message HUB komunikace - Parking app a Fuel") == nil, "a meeting title is not a name")
        check(TeamsParticipants.personName(from: "Jan ze skladu 3") == nil, "a label with a digit is not a name")
        check(TeamsParticipants.personName(from: "Dr. Eva Procházková") == "Dr. Eva Procházková", "a title with a full stop is a name")
        check(TeamsParticipants.isSamePerson("Jiri Novak", "Jiří Novák"), "the owner is recognised without diacritics and case")
        check(!TeamsParticipants.isSamePerson("Kristýna Marková", "Jiří Novák"), "other people are not the owner")
        check(!TeamsParticipants.isSamePerson("Jan Test", nil), "no owner name means nobody is excluded")
        check(Notetaker.largestUnknown(["a": 5, "b": 9, "c": 20], among: ["a", "b", "c"], known: ["c": "Petr"]) == "b",
              "the sole remote voice is the largest unknown cluster")
        check(Notetaker.largestUnknown(["a": 5], among: ["a"], known: ["a": "Petr"]) == nil,
              "no unknown cluster means no sole remote voice")
    }

    static func echoAndColors() {
        let remote = "Chorvati maji jistotu v tom, ze to odklikali spravne, pozdeji se na to podivame"
        let items: [(isMe: Bool, time: TimeInterval, text: String)] = [
            (isMe: false, time: 100, text: remote),
            (isMe: true, time: 102, text: "Chorvati maji jistotu v tom, ze to odklikali"),
            (isMe: true, time: 300, text: "Ja jsem rekl neco uplne jineho a vlastniho"),
            (isMe: true, time: 101, text: "ok"),
        ]
        let keep = Notetaker.echoFlags(items)
        check(keep == [true, false, true, true], "a mic line that repeats the other side at the same time is dropped")
        check(Notetaker.echoFlags([(isMe: true, time: 5, text: "Ahoj, jak se mas dneska")]) == [true], "a mic line alone is kept")
        check(TranscriptBubble.color(for: "Kristýna Marková") == TranscriptBubble.color(for: "Kristýna Marková"), "a speaker keeps the same colour")
        let saved = TranscriptBubble.meetingColors
        TranscriptBubble.assignColors(["Já", "Jan Šebek", "Kristýna Marková", "Osoba 1", "Ostatní", "Host 1", "Jan Šebek"])
        check(Set(TranscriptBubble.meetingColors.values).count == 5 && TranscriptBubble.meetingColors["Já"] == nil,
              "every speaker of a meeting has a colour of their own; Já keeps the green")
        TranscriptBubble.meetingColors = saved
    }

    static func speakerUnify() {
        func voice(_ seed: Float) -> [Float] { (0..<64).map { sin(Float($0) * seed) } }
        let petr = voice(0.3), jana = voice(1.7)
        check(cosine(petr, petr) > 0.99 && cosine(petr, jana) < 0.5, "test voices differ")

        let swapped = SpeakerUnify.relabel("**A** _00:01_: x\n**B** _00:02_: y", ["A": "B", "B": "C"])
        check(swapped == "**B** _00:01_: x\n**C** _00:02_: y", "relabel does not chain renames")

        // Part 1: Host 1 = Petr. Part 2: Host 1 = Jana, Host 2 = Petr.
        let part1 = (markdown: "# A\n\n**Host 1** _00:01_: ahoj\n**Já** _00:02_: čau",
                     samples: [SpeakerSample(label: "Host 1", embedding: petr, seconds: 30)])
        let part2 = (markdown: "# B\n\n**Host 1** _00:01_: dobrý den\n**Host 2** _00:05_: zase já",
                     samples: [SpeakerSample(label: "Host 1", embedding: jana, seconds: 20),
                               SpeakerSample(label: "Host 2", embedding: petr, seconds: 10)])
        let unified = SpeakerUnify.unify(parts: [part1, part2])
        check(unified.parts[1].contains("**Host 1** _00:05_: zase já"), "same voice in a later part keeps its earlier label")
        check(!unified.parts[1].contains("**Host 1** _00:01_: dobrý den"), "a different voice does not reuse a taken label")
        check(Set(unified.samples.map(\.label)).count == unified.samples.count, "one sample per merged label")

        let pairs = SpeakerUnify.sameVoicePairs([
            SpeakerSample(label: "Osoba 1", embedding: petr, seconds: 40),
            SpeakerSample(label: "Host 1", embedding: petr, seconds: 10),
            SpeakerSample(label: "Osoba 2", embedding: jana, seconds: 30),
            SpeakerSample(label: "Já", embedding: jana, seconds: 30)
        ], threshold: SpeakerUnify.autoThreshold)
        check(pairs.isEmpty, "a mic voice and a call voice are never merged; never into Já")
        let same = SpeakerUnify.sameVoicePairs([SpeakerSample(label: "Host 1", embedding: petr, seconds: 10),
                                                SpeakerSample(label: "Host 2", embedding: petr, seconds: 40)], threshold: SpeakerUnify.autoThreshold)
        check(same.count == 1 && same[0].from == "Host 1" && same[0].into == "Host 2", "shorter generic voice merges into the longer one")
        let named = SpeakerUnify.sameVoicePairs([SpeakerSample(label: "Osoba 3", embedding: petr, seconds: 13),
                                                 SpeakerSample(label: "Jan Šebek", embedding: petr, seconds: 43)], threshold: SpeakerUnify.autoThreshold)
        check(named.first?.into == "Jan Šebek", "a generic voice joins a named person on either channel")

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-selftest-\(UUID().uuidString).md")
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: SpeakerSample.sidecarURL(for: file))
        }
        try? "# T\n\n**Host 2** _00:01_: a\n\n**Host 1** _00:02_: b\n".write(to: file, atomically: true, encoding: .utf8)
        if let data = try? JSONEncoder().encode([SpeakerSample(label: "Host 2", embedding: petr, seconds: 40),
                                                 SpeakerSample(label: "Host 1", embedding: petr, seconds: 10)]) {
            try? data.write(to: SpeakerSample.sidecarURL(for: file))
        }
        let merged = SpeakerUnify.mergeSameVoices(transcript: file)
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        check(merged.count == 1 && !text.contains("**Host 1**") && text.contains("**Host 2** _00:02_: b"),
              "same voices are merged in the transcript file")

        // A sample whose lines were renamed (Teams name) must not block other merges.
        try? "# T\n\n**Petr Novák** _00:01_: a\n\n**Host 3** _00:02_: b\n\n**Host 5** _00:03_: c\n\n**Host 4** _00:04_: d\n"
            .write(to: file, atomically: true, encoding: .utf8)
        let other = voice(2.9)
        if let data = try? JSONEncoder().encode([SpeakerSample(label: "Host 1", embedding: petr, seconds: 10),
                                                 SpeakerSample(label: "Host 3", embedding: petr, seconds: 40),
                                                 SpeakerSample(label: "Host 5", embedding: other, seconds: 5),
                                                 SpeakerSample(label: "Host 4", embedding: other, seconds: 30)]) {
            try? data.write(to: SpeakerSample.sidecarURL(for: file))
        }
        let later = SpeakerUnify.mergeSameVoices(transcript: file)
        check(later.contains { $0.from == "Host 5" && $0.into == "Host 4" }, "a stale sample does not block other merges")
    }

    /// Merging a speaker into "Já" or into another named speaker: lines, samples, menus.
    static func mergeIntoMe() {
        let me: [Float] = [1, 0, 0], caller: [Float] = [0, 1, 0], jan: [Float] = [0, 0, 1]
        // Into "Já": the user's sample stays even when the merged voice is longer; the other voice is dropped.
        let samples = [SpeakerSample(label: "Já", embedding: me, seconds: 20),
                       SpeakerSample(label: "Osoba 4", embedding: caller, seconds: 90),
                       SpeakerSample(label: "Tomáš Krejčí", embedding: jan, seconds: 30)]
        let intoMe = SpeakerUnify.mergedSamples(samples, from: "Osoba 4", into: "Já")
        check(intoMe.count == 2 && intoMe.first { $0.label == "Já" }?.embedding == me && !intoMe.contains { $0.label == "Osoba 4" },
              "merge into Já keeps the user's own sample, never the other voice")
        // Without a sample of "Já" the merged voice still does not become the user's.
        let noOwn = SpeakerUnify.mergedSamples(Array(samples.dropFirst()), from: "Osoba 4", into: "Já")
        check(!noOwn.contains { $0.label == "Já" } && noOwn.count == 1, "merge into Já without an own sample adds none")
        // A named speaker into "Já" too.
        let namedIntoMe = SpeakerUnify.mergedSamples(samples, from: "Tomáš Krejčí", into: "Já")
        check(namedIntoMe.map(\.label).sorted() == ["Osoba 4", "Já"].sorted() && namedIntoMe.first { $0.label == "Já" }?.seconds == 20,
              "a named speaker merged into Já leaves the user's sample")
        // Named into named: the longest sample of the two stays, once.
        let named = SpeakerUnify.mergedSamples(samples + [SpeakerSample(label: "Petr Novák", embedding: caller, seconds: 10)],
                                               from: "Petr Novák", into: "Tomáš Krejčí")
        check(named.filter { $0.label == "Tomáš Krejčí" }.count == 1 && named.first { $0.label == "Tomáš Krejčí" }?.seconds == 30
              && !named.contains { $0.label == "Petr Novák" }, "named into named keeps the longest sample once")

        // The transcript file: "Osoba 4" lines become "Já", the sidecar keeps the user's sample.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-selftest-\(UUID().uuidString).md")
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: SpeakerSample.sidecarURL(for: file))
        }
        try? "# T\n\n**Já** _00:01_: a\n\n**Osoba 4** _00:02_: b\n\n**Osoba 44** _00:03_: c\n".write(to: file, atomically: true, encoding: .utf8)
        if let data = try? JSONEncoder().encode(samples) { try? data.write(to: SpeakerSample.sidecarURL(for: file)) }
        let done = SpeakerUnify.merge("Osoba 4", into: "Já", transcript: file)
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        let saved = (try? Data(contentsOf: SpeakerSample.sidecarURL(for: file)))
            .flatMap { try? JSONDecoder().decode([SpeakerSample].self, from: $0) } ?? []
        check(done && text.contains("**Já** _00:02_: b") && text.contains("**Osoba 44** _00:03_: c") && !text.contains("**Osoba 4**"),
              "merge into Já relabels only that speaker's lines")
        check(saved.first { $0.label == "Já" }?.embedding == me && saved.count == 2, "the sidecar keeps Já's own sample after a merge")
        check(SpeakerUnify.merge("Tomáš Krejčí", into: "Já", transcript: file) == false, "a label without lines changes nothing")

        // Menus: "Já" first under "Same person as" when the user speaks, named speakers in "Merge with", never the label.
        check(SpeakerMenus.samePerson(label: "Osoba 4", meSpeaks: true, named: ["Tomáš Krejčí"], people: []) == ["Já", "Tomáš Krejčí"],
              "same person as offers Já first")
        check(SpeakerMenus.samePerson(label: "Osoba 4", meSpeaks: false, named: ["Tomáš Krejčí"], people: ["Tomáš Krejčí"]).isEmpty,
              "Já is not offered when the user does not speak")
        check(SpeakerMenus.mergeTargets(label: "Osoba 4", meSpeaks: true, named: ["Tomáš Krejčí"], others: ["Osoba 2", "Osoba 4"])
              == ["Já", "Tomáš Krejčí", "Osoba 2"], "merge with lists Já, named and other labels, never itself")
        check(SpeakerMenus.mergeTargets(label: "Tomáš Krejčí", meSpeaks: true, named: ["Tomáš Krejčí", "Petr Novák"], others: ["Osoba 1"])
              == ["Já", "Petr Novák", "Osoba 1"], "a named speaker can merge into Já or another named speaker")
        check(AppModel.isOwnerName("Já", owner: "Jana Dvořáková") && AppModel.isOwnerName(" ja ", owner: "")
              && AppModel.isOwnerName("Jana Dvorakova", owner: "Jana Dvořáková") && !AppModel.isOwnerName("Jana", owner: "Jana Dvořáková")
              && !AppModel.isOwnerName("", owner: ""), "Já or the user's full name is the user (a merge into Já, never a saved voice)")
    }

    /// Live labels of microphone speech units in a phone call (mic only).
    static func micUnitLabels() {
        // Whisper's segments go to the speech stretch they overlap most; one in a pause to the nearest stretch.
        let units = [0..<48_000, 64_000..<112_000, 128_000..<160_000]     // 0–3 s, 4–7 s, 8–10 s
        let owners = Notetaker.unitOwners([(start: 0.2, end: 2.9), (start: 2.8, end: 6.5), (start: 7.1, end: 7.4),
                                           (start: 8.1, end: 12.0)], units: units)
        check(owners == [0, 1, 1, 2], "segments go to the stretch they overlap most, else the nearest")
        check(Notetaker.unitOwners([(start: 0, end: 1)], units: []) == [0], "no stretches: everything is the one chunk")

        // A voice close to the profile without matching it stays the user's only when nothing else is closer.
        check(MicOnlyLabels.isMine(similarity: 0.5, others: [0.3]) && !MicOnlyLabels.isMine(similarity: 0.5, others: [0.6])
              && !MicOnlyLabels.isMine(similarity: 0.42, others: []), "a near-profile voice is mine only above the floor and ahead")

        // Phone call: the user at −25 dB, the caller from the loudspeaker at −40 dB.
        var labels = MicOnlyLabels()
        check(labels.label(seconds: 1.0, level: -30, voice: nil) == "Já", "before any voice is known a short stretch keeps the user")
        _ = labels.label(seconds: 4, level: -25, voice: "Já")
        _ = labels.label(seconds: 5, level: -40, voice: "Osoba 1")
        _ = labels.label(seconds: 3, level: -26, voice: "Já")
        check(labels.mainOther?.label == "Osoba 1", "the caller is the main other voice")
        check(labels.label(seconds: 1.2, level: -41, voice: nil) == "Osoba 1", "a short quiet stretch is the caller")
        check(labels.label(seconds: 1.2, level: -24, voice: nil) == "Já", "a short loud stretch is the user")
        check(labels.label(seconds: 1.2, level: -32.5, voice: nil) == "Já", "halfway between the two the previous speaker goes on")
        _ = labels.label(seconds: 2, level: -40, voice: "Osoba 1")
        check(labels.label(seconds: 1.0, level: nil, voice: nil) == "Osoba 1", "no level: the previous speaker goes on")
        // Levels too close to tell (a room): the previous speaker.
        var room = MicOnlyLabels()
        _ = room.label(seconds: 4, level: -25, voice: "Já")
        _ = room.label(seconds: 4, level: -28, voice: "Osoba 1")
        check(room.label(seconds: 1, level: -25, voice: nil) == "Osoba 1", "voices close in level: the previous speaker goes on")

        // LiveVoices in a phone call: a voice 0.45–0.6 close joins the voice heard before, a new short voice opens nothing.
        let voices = LiveVoices()
        let caller: [Float] = [1, 0, 0]
        check(voices.label(for: caller, prefix: "Osoba", first: nil, named: [], cautious: .init(seconds: 1.8)) == nil,
              "a new voice under 3 s opens no label in a phone call")
        check(voices.label(for: caller, prefix: "Osoba", first: nil, named: [], cautious: .init(seconds: 4)) == "Osoba 1",
              "a new voice of 3 s or more gets a label")
        let drifted: [Float] = [0.5, 0.85, 0]    // cosine ≈ 0.51 to the caller
        check(voices.label(for: drifted, prefix: "Osoba", first: nil, named: [], cautious: .init(seconds: 5)) == "Osoba 1",
              "a voice 0.45–0.6 close joins the caller in a phone call")
        // A drifted caller voice (0.3–0.45) joins the voice its level points to instead of opening a label of its own.
        let far: [Float] = [0.35, 0.94, 0]       // cosine ≈ 0.35 to the first caller voice
        let byLevel = LiveVoices()
        _ = byLevel.label(for: caller, prefix: "Osoba", first: nil, named: [], cautious: .init(seconds: 4))
        check(byLevel.label(for: far, prefix: "Osoba", first: nil, named: [], cautious: .init(seconds: 4, levelSide: "Osoba 1")) == "Osoba 1",
              "a drifted voice joins the voice its level points to")
        check(byLevel.label(for: [0, 0, 1], prefix: "Osoba", first: nil, named: [], cautious: .init(seconds: 4, levelSide: "Osoba 1")) == "Osoba 2",
              "a different voice opens its own label even when its level fits")
        var picks = MicOnlyLabels()
        check(picks.levelPick(-40) == nil, "no level pick before both voices are known")
        _ = picks.label(seconds: 4, level: -25, voice: "Já")
        _ = picks.label(seconds: 4, level: -42, voice: "Osoba 1")
        check(picks.levelPick(-41) == "Osoba 1" && picks.levelPick(-26) == "Já" && picks.levelPick(-33.5) == nil,
              "the level points to the caller, the user, or neither")
        // The voice's verdict. A colleague near the user's voice (0.47) who is a saved person keeps their name, even
        // before any other voice has a label; a stretch whose level points to the caller is never "Já" by the floor.
        let colleague: [Float] = [0, 1, 0]
        let saved = [SpeakerProfile(name: "Petr Novák", embedding: colleague, seconds: 30)]
        check(MicOnlyLabels.verdict(matchesProfile: false, similarity: 0.47, others: saved.map { cosine($0.embedding, colleague) },
                                    savedPerson: SpeakerProfile.best(for: colleague, in: saved) != nil, levelSide: nil) == .other
              && LiveVoices().label(for: colleague, prefix: "Osoba", first: nil, named: saved, cautious: .init(seconds: 2)) == "Petr Novák",
              "a saved person near the user's voice gets their name, not Já")
        check(MicOnlyLabels.verdict(matchesProfile: false, similarity: 0.47, others: [], savedPerson: false, levelSide: nil) == .mine,
              "a near-profile voice with nothing closer is the user's")
        check(MicOnlyLabels.verdict(matchesProfile: false, similarity: 0.5, others: [0.3], savedPerson: false, levelSide: "Osoba 1") == .other,
              "a near-profile voice at the caller's level is not Já by the floor")
        check(MicOnlyLabels.verdict(matchesProfile: true, similarity: 0.7, others: [0.3], savedPerson: true, levelSide: "Osoba 1") == .mine,
              "a voice matching the profile is always the user's")
        check(MicOnlyLabels.verdict(matchesProfile: false, similarity: 0.4, others: [0.56], savedPerson: false, levelSide: "Já") == .byLevel
              && MicOnlyLabels.verdict(matchesProfile: false, similarity: 0.4, others: [0.56], savedPerson: false, levelSide: nil) == .other
              && MicOnlyLabels.verdict(matchesProfile: false, similarity: 0.4, others: [0.7], savedPerson: false, levelSide: "Já") == .other,
              "a voice near the profile at the user's level goes by the level, unless another voice matches it")
        // A saved person close (0.5) to a numbered voice keeps their name instead of joining it.
        let mixed = LiveVoices()
        _ = mixed.label(for: caller, prefix: "Osoba", first: nil, named: [], cautious: .init(seconds: 4))
        let petr: [Float] = [0.5, 0.866, 0]          // cosine 0.5 to the caller
        check(mixed.label(for: petr, prefix: "Osoba", first: nil, named: [SpeakerProfile(name: "Petr Novák", embedding: petr, seconds: 30)],
                          cautious: .init(seconds: 4, levelSide: "Osoba 1")) == "Petr Novák",
              "a saved person does not join a numbered voice below the match threshold")
        // The level join only while one other voice is known and the stretch sits at its level.
        var call = MicOnlyLabels()
        _ = call.label(seconds: 4, level: -25, voice: "Já")
        _ = call.label(seconds: 4, level: -42, voice: "Osoba 1")
        check(call.levelJoinSide(-41, voices: ["Osoba 1"]) == "Osoba 1", "a phone call: the level join points to the caller")
        check(call.levelJoinSide(-41, voices: ["Osoba 1", "Osoba 2"]) == "Osoba 1", "a stray short voice does not stop the level join")
        _ = call.label(seconds: 20, level: -42, voice: "Osoba 1")
        _ = call.label(seconds: 12, level: -36, voice: "Osoba 2")
        check(call.levelJoinSide(-41, voices: ["Osoba 1", "Osoba 2"]) == nil, "a second voice with real speech (a room): no level join")
        check(call.levelJoinSide(-37.5, voices: ["Osoba 1"]) == nil, "a stretch off the caller's level: no level join")
        check(call.levelJoinSide(-26, voices: ["Osoba 1"]) == nil, "the user's level: no level join")
        let strict = LiveVoices()
        _ = strict.label(for: caller, prefix: "Osoba", first: nil, named: [])
        check(strict.label(for: drifted, prefix: "Osoba", first: nil, named: []) == "Osoba 2",
              "without caution (Teams call) the same voice opens a new label, as before")
    }

    static func writingFeatures() {
        let snippets = [Snippet(cue: "můj podpis", text: "S pozdravem\nJiří")]
        check(Snippets.apply("Můj podpis.", snippets: snippets) == "S pozdravem\nJiří", "a spoken cue becomes the snippet")
        check(Snippets.apply("Pošli to, můj podpis", snippets: snippets) == "Pošli to, S pozdravem\nJiří", "a cue inside a sentence is replaced")
        check(Snippets.apply("Bez snippetu", snippets: snippets) == "Bez snippetu", "other text is unchanged")

        check(WritingStyle.apply("ahoj jak se máš", style: .formal) == "Ahoj jak se máš.", "formal: capital and full stop")
        check(WritingStyle.apply("Ahoj jak se máš.", style: .casual) == "Ahoj jak se máš", "casual: no full stop")
        check(WritingStyle.apply("Ahoj jak se máš.", style: .veryCasual) == "ahoj jak se máš", "very casual: small letter")
        check(WritingStyle.apply("NASA letí.", style: .veryCasual) == "NASA letí", "very casual keeps acronyms")
        check(WritingStyle.apply("Co dál?", style: .formal) == "Co dál?", "formal keeps a question mark")
        check(WritingStyle.apply("Ahoj Petře,", style: .formal) == "Ahoj Petře.", "formal: a trailing comma becomes a full stop")
        check(WritingStyle.apply("Řekl „ano.“", style: .formal) == "Řekl „ano.“", "formal: no second stop after a quote")
        check(WritingStyle.apply("jablka, hrušky atd.", style: .casual) == "Jablka, hrušky atd.", "casual keeps the dot of atd.")
        check(WritingStyle.apply("Pošli to firmě XY s.r.o.", style: .veryCasual) == "pošli to firmě XY s.r.o.", "very casual keeps s.r.o.")

        // Learning skips noise and counts a word once per text.
        let noiseCounts: [String: Int] = {
            var counts: [String: Int] = [:]
            LearnedVocabulary.add("ČNKO, ČNKO, ČNKO, ČNKO, ČNKO, ČNKO, ČNKO, ČNKO", to: &counts)
            LearnedVocabulary.add("Volal Honza, Honza a zase Honza, pak OK a SFMC.", to: &counts)
            return counts
        }()
        check(noiseCounts["ČNKO"] == nil, "learning skips recognizer noise")
        check(noiseCounts["Honza"] == 1 && noiseCounts["SFMC"] == 1 && noiseCounts["OK"] == nil,
              "learning counts a name once per text, keeps acronyms, drops interjections")

        // Transcript cleanup: noise line and echo of a remote line on the mic channel go, the rest stays.
        let dirty = """
        # T

        **Host 1** _00:10_: Dobře, tak to pošleme klientovi do pátku.

        **Já** _00:11_: dobře tak to pošleme klientovi do pátku

        **Host 1** _00:20_: ČNKO, ČNKO, ČNKO, ČNKO, ČNKO, ČNKO, ČNKO

        **Já** _00:30_: Souhlasím, připravím podklady.
        """
        let cleaned = TranscriptCleanup.clean(dirty)
        check(cleaned.noise == 1 && cleaned.echo == 1, "cleanup finds one noise and one echo line (\(cleaned.noise)/\(cleaned.echo))")
        check(cleaned.text.contains("připravím podklady") && cleaned.text.contains("klientovi do pátku.")
              && !cleaned.text.contains("ČNKO") && !cleaned.text.contains("\n\n\n"), "cleanup keeps real lines and tidy spacing")

        check(ActiveContext.label(app: "Google Chrome", windowTitle: "Doručená pošta - Gmail") == "Google Chrome · Gmail",
              "browser site from the window title")
        check(ActiveContext.label(app: "Microsoft Teams", windowTitle: "Gmail") == "Microsoft Teams", "apps other than browsers keep their name")
        check(InsightsView.AppKind.of("Google Chrome · Gmail") == .email, "Gmail in a browser counts as e-mail")
        check(InsightsView.AppKind.of("Google Chrome · ChatGPT") == .ai, "ChatGPT in a browser counts as AI")
        check(InsightsView.AppKind.of("Google Chrome") == .browser, "a browser without a known site counts as web")
        check(InsightsView.AppKind.of("Dictum") == .other, "an unknown app counts as other apps")
        check(InsightsView.appList(["Google Chrome", "Dictum", "Finder", "Xcode"]) == "Google Chrome, Dictum +2",
              "a row names its two biggest apps")
        check(WritingStyle.Group.of(app: "Slack") == .work && WritingStyle.Group.of(app: "WhatsApp") == .personal,
              "style groups by app")

        check(Transforms.systemPrompt(for: Transforms.defaults[0]).contains("jen výsledným textem"),
              "transform prompt asks for the bare result")
        check(Set(Transforms.defaults.map(\.name)).count == Transforms.defaults.count, "default transforms have unique names")
        check(RuleSummarizer.isLooping("ČNK, OK, Říčan, ČNK, OK, Říčan, ČNK, OK, Říčan, ČNK, OK"),
              "dictation noise is recognised and not pasted")
        check(!RuleSummarizer.isLooping("Ahoj Petře, pošli mi prosím ty podklady do pátku."),
              "a normal dictation is pasted")
    }

    static func audioImport() {
        // 1 s of a 440 Hz tone at 44.1 kHz mono → 16 kHz samples.
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-selftest-\(UUID().uuidString).caf")
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-selftest-\(UUID().uuidString).wav")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: target)
        }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100) else {
            check(false, "test audio buffer")
            return
        }
        buffer.frameLength = 44_100
        for i in 0..<44_100 { buffer.floatChannelData![0][i] = 0.3 * sin(Float(i) * 2 * .pi * 440 / 44_100) }
        do {
            let file = try AVAudioFile(forWriting: source, settings: format.settings)
            try file.write(from: buffer)
        } catch {
            check(false, "test audio written: \(error)")
            return
        }
        let samples = (try? AudioImport.samples(from: source)) ?? []
        check(abs(samples.count - 16_000) < 400, "imported audio is resampled to 16 kHz (\(samples.count) samples)")
        check((samples.map { abs($0) }.max() ?? 0) > 0.2, "imported audio keeps its level")
        try? AudioImport.importRecording(source, as: target)
        let written = try? AudioFile.read(from: target)
        check((written?.system.count ?? 0) > 15_000 && (written?.mic.allSatisfy { $0 == 0 } ?? false),
              "imported recording goes to the others channel, mic silent")
        check(!AudioImport.isDictumFormat(target), "a foreign file is never taken as a Dictum two-channel recording")

        // Stereo with the voice on the right channel only: the import must not lose it.
        let stereoURL = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-selftest-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: stereoURL) }
        if let stereo = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2),
           let buffer2 = AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: 48_000) {
            buffer2.frameLength = 48_000
            for i in 0..<48_000 {
                buffer2.floatChannelData![0][i] = 0
                buffer2.floatChannelData![1][i] = 0.3 * sin(Float(i) * 2 * .pi * 300 / 48_000)
            }
            try? AVAudioFile(forWriting: stereoURL, settings: stereo.settings).write(from: buffer2)
            let mono = (try? AudioImport.samples(from: stereoURL)) ?? []
            check((mono.map { abs($0) }.max() ?? 0) > 0.1, "a voice on the right channel survives the import")
        }
    }

    /// Dictum account: PKCE, sign-in URLs, the callback, the session, request building, consent payloads and the
    /// gate. Pure functions only: nothing here talks to Supabase or reads the Keychain.
    static func accountRules() {
        // PKCE: the published example of RFC 7636, Appendix B.
        check(PKCE.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM",
              "account: PKCE S256 challenge matches the RFC 7636 example")
        let verifier = PKCE.verifier(), other = PKCE.verifier()
        let challenge = PKCE.challenge(for: verifier)
        check(PKCE.isValidVerifier(verifier) && verifier.count == 86 && verifier != other,
              "account: PKCE verifier is random, 86 URL-safe characters")
        check(challenge.count == 43 && !challenge.contains("=") && !challenge.contains("+") && !challenge.contains("/")
              && challenge == PKCE.challenge(for: verifier),
              "account: PKCE challenge is unpadded base64url and deterministic")
        check(!PKCE.isValidVerifier("short") && !PKCE.isValidVerifier(String(repeating: "a", count: 42) + "+"),
              "account: PKCE rejects a short verifier or one with + ")

        // Configuration from Info.plist.
        let config = SupabaseConfig.from(info: ["DictumSupabaseURL": "https://demo.supabase.co/", "DictumSupabaseKey": "sb_publishable_x"])
        check(config?.url.absoluteString == "https://demo.supabase.co" && config?.key == "sb_publishable_x",
              "account: configuration read, trailing slash dropped")
        check(SupabaseConfig.from(info: ["DictumSupabaseURL": "https://demo.supabase.co"]) == nil
              && SupabaseConfig.from(info: ["DictumSupabaseURL": "http://demo.supabase.co", "DictumSupabaseKey": "k"]) == nil
              && SupabaseConfig.from(info: nil) == nil,
              "account: no configuration without a key, without https or without Info.plist")
        check(SupabaseConfig.current?.url.host == "okyspwqmjqnracovovzb.supabase.co"
              && SupabaseConfig.current?.key.hasPrefix("sb_publishable_") == true
              && SupabaseConfig.current?.googleClientID?.hasSuffix(".apps.googleusercontent.com") == true,
              "account: Info.plist carries the project URL, the publishable key and the Google client")
        let googleClient = "123-abc.apps.googleusercontent.com"
        check(GoogleDirect.callbackScheme(clientID: googleClient) == "com.googleusercontent.apps.123-abc"
              && GoogleDirect.redirect(clientID: googleClient) == "com.googleusercontent.apps.123-abc:/oauth2redirect"
              && !GoogleDirect.isClientID("x") && !GoogleDirect.isClientID(".apps.googleusercontent.com")
              && SupabaseConfig.from(info: ["DictumSupabaseURL": "https://p.supabase.co", "DictumSupabaseKey": "k",
                                            "DictumGoogleClientID": "nonsense"])?.googleClientID == nil,
              "google: the redirect is the reversed client ID; an invalid client ID is ignored")
        let googleURL = GoogleDirect.authorize(clientID: googleClient, challenge: "ch", state: "st", hashedNonce: "hn")
        let googleItems = URLComponents(url: googleURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        check(googleURL.host == "accounts.google.com"
              && googleItems.first { $0.name == "code_challenge_method" }?.value == "S256"
              && googleItems.first { $0.name == "scope" }?.value == "openid email profile"
              && googleItems.first { $0.name == "nonce" }?.value == "hn"
              && googleItems.first { $0.name == "state" }?.value == "st",
              "google: the sign-in page asks with PKCE, state and nonce")
        let redirect = { (query: String) in URL(string: "com.googleusercontent.apps.123-abc:/oauth2redirect?" + query)! }
        check(GoogleDirect.parse(redirect("state=st&code=4%2Fabc"), clientID: googleClient, state: "st") == .code("4/abc")
              && GoogleDirect.parse(redirect("state=other&code=x"), clientID: googleClient, state: "st") == .wrongState
              && GoogleDirect.parse(redirect("error=access_denied&state=st"), clientID: googleClient, state: "st") == .error("access_denied")
              && GoogleDirect.parse(redirect("error=access_denied&state=old"), clientID: googleClient, state: "st") == .wrongState
              && GoogleDirect.parse(URL(string: "dictum://auth-callback?code=x")!, clientID: googleClient, state: "st") == nil,
              "google: the redirect gives the code only with this sign-in's state")
        check(GoogleDirect.hashedNonce("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
              "google: the nonce goes to Google as SHA-256 hex")
        check(String(decoding: GoogleDirect.form([("a", "x y"), ("b", "1/2+3")]), as: UTF8.self) == "a=x%20y&b=1%2F2%2B3"
              && GoogleDirect.idToken(Data(#"{"id_token":"t.k.n","access_token":"a"}"#.utf8)) == "t.k.n"
              && GoogleDirect.idToken(Data("{}".utf8)) == nil,
              "google: the token request is form-encoded and the ID token is read from the answer")
        guard let config else { return }

        // The authorize URL.
        func query(_ url: URL) -> [String: String] {
            Dictionary((URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") },
                       uniquingKeysWith: { first, _ in first })
        }
        let azure = SupabaseAuthURL.authorize(config: config, provider: .azure, challenge: "abc")
        let azureQuery = query(azure)
        check(azure.host == "demo.supabase.co" && azure.path == "/auth/v1/authorize" && azureQuery["provider"] == "azure"
              && azureQuery["redirect_to"] == "dictum://auth-callback" && azureQuery["code_challenge"] == "abc"
              && azureQuery["code_challenge_method"] == "s256" && azureQuery["scopes"] == "email openid profile",
              "account: Microsoft authorize URL with PKCE, redirect and scopes")
        check(query(SupabaseAuthURL.authorize(config: config, provider: .facebook, challenge: "abc"))["scopes"] == "email public_profile"
              && query(SupabaseAuthURL.authorize(config: config, provider: .google, challenge: "abc"))["scopes"] == nil,
              "account: Facebook asks for e-mail, Google for its defaults")
        check(!azure.absoluteString.contains(" ") && !azure.absoluteString.contains("+"),
              "account: scopes are percent-encoded, no raw spaces or plus signs")
        check(AuthProvider.allCases.map(\.title) == ["Google", "Microsoft", "Facebook"] && AuthProvider.title(of: "azure") == "Microsoft"
              && AuthProvider.title(of: "github") == "Github" && AuthProvider.title(of: nil) == "-",
              "account: provider names as people know them")

        // The callback.
        check(AuthCallback.parse(URL(string: "dictum://auth-callback?code=c0de-1")!) == .code("c0de-1"),
              "account: callback with a code")
        check(AuthCallback.parse(URL(string: "dictum://auth-callback?error=access_denied&error_description=User+denied+access")!)
              == .error("User denied access"), "account: callback with an error description")
        check(AuthCallback.parse(URL(string: "dictum://auth-callback#error=server_error&error_description=Unsupported%20provider%3A%20provider%20is%20not%20enabled")!)
              == .error("Unsupported provider: provider is not enabled"), "account: callback error in the fragment")
        check(AuthCallback.parse(URL(string: "dictum://other?code=x")!) == nil && AuthCallback.parse(URL(string: "https://auth-callback?code=x")!) == nil
              && AuthCallback.parse(URL(string: "dictum://auth-callback")!) == nil,
              "account: other links and an empty callback are not a sign-in")
        check(AccountError.from(message: "Unsupported provider: provider is not enabled", provider: .facebook) == .providerDisabled("Facebook")
              && AccountError.from(message: "access_denied", provider: .google) == .cancelled
              && AccountError.from(message: "boom", provider: .google) == .server("boom")
              && AccountError.from(message: #"Provider (issuer "https://accounts.google.com") is not enabled"#, provider: .google)
                == .providerDisabled("Google"),
              "account: a switched-off provider is told apart from other errors")
        check(AuthSettings.enabledProviders(Data(#"{"external":{"google":true,"azure":false,"facebook":true,"email":true}}"#.utf8))
              == ["google", "facebook", "email"] && AuthSettings.enabledProviders(Data("[]".utf8)) == nil,
              "account: enabled providers read from the project settings")
        check(AuthSettings.shownProviders(enabled: ["google", "email"]) == [.google]
              && AuthSettings.shownProviders(enabled: ["facebook", "google"]) == [.google, .facebook]
              && AuthSettings.shownProviders(enabled: ["email"]) == AuthProvider.allCases
              && AuthSettings.shownProviders(enabled: nil) == AuthProvider.allCases,
              "account: only switched-on providers get a button, unknown settings show all")

        // The session.
        let json = #"""
        {"access_token":"at","token_type":"bearer","expires_in":3600,"expires_at":1800000000,"refresh_token":"rt",
         "user":{"id":"11111111-2222-3333-4444-555555555555","email":"jana.testova@example.com",
                 "user_metadata":{"name":"Jana Testová","avatar_url":"https://example.com/a.png"},
                 "app_metadata":{"provider":"azure","providers":["azure"]}}}
        """#
        let session = SupabaseSession.decode(Data(json.utf8))
        check(session?.access_token == "at" && session?.refresh_token == "rt" && session?.user.email == "jana.testova@example.com"
              && session?.fullName == "Jana Testová" && session?.user.app_metadata?.provider == "azure",
              "account: session decoded, name falls back to user_metadata.name")
        check(session?.expiry(received: Date(timeIntervalSince1970: 0)) == Date(timeIntervalSince1970: 1_800_000_000),
              "account: expires_at wins over expires_in")
        let noExpiresAt = SupabaseSession.decode(Data(#"{"access_token":"a","refresh_token":"r","expires_in":600,"user":{"id":"u"}}"#.utf8))
        let received = Date(timeIntervalSince1970: 1_000)
        check(noExpiresAt?.expiry(received: received) == Date(timeIntervalSince1970: 1_600) && noExpiresAt?.fullName == nil,
              "account: expiry from expires_in when expires_at is missing")
        check(SupabaseSession.decode(Data(#"{"access_token":"a","user":{"id":"u"}}"#.utf8)) == nil,
              "account: a session without a refresh token is rejected")
        let expiry = Date(timeIntervalSince1970: 10_000)
        check(SupabaseSession.isExpired(expiry: expiry, now: Date(timeIntervalSince1970: 9_970))
              && !SupabaseSession.isExpired(expiry: expiry, now: Date(timeIntervalSince1970: 9_000))
              && SupabaseSession.isExpired(expiry: expiry, now: Date(timeIntervalSince1970: 10_001)),
              "account: the access token is refreshed a minute before it expires")
        if let session {
            let stored = StoredSession(session: session)
            check(stored.userID == "11111111-2222-3333-4444-555555555555" && stored.provider == "azure"
                  && StoredSession.decode(stored.encoded()) == stored && !(stored.encoded() ?? "").contains("\"at\""),
                  "account: stored session round-trips and keeps no access token")
        }
        check(StoredSession.decode("{}") == nil && StoredSession.decode(nil) == nil
              && StoredSession.decode(#"{"refreshToken":"","userID":"u"}"#) == nil,
              "account: an empty or broken Keychain value is no session")
        check(AccountError.isInvalidRefresh(status: 400, data: Data(#"{"error_code":"refresh_token_not_found","msg":"Invalid Refresh Token: Refresh Token Not Found"}"#.utf8))
              && AccountError.isInvalidRefresh(status: 400, data: Data(#"{"error":"invalid_grant","error_description":"Invalid Refresh Token: Already Used"}"#.utf8))
              && !AccountError.isInvalidRefresh(status: 500, data: Data())
              && !AccountError.isInvalidRefresh(status: 429, data: Data(#"{"error_code":"over_request_rate_limit"}"#.utf8))
              && !AccountError.isInvalidRefresh(status: 400, data: Data(#"{"error_code":"validation_failed"}"#.utf8)),
              "account: only a refused refresh token signs out, not a server or rate-limit error")
        check(AccountError.isOffline(URLError(.notConnectedToInternet)) && !AccountError.isOffline(URLError(.badServerResponse)),
              "account: no network is recognised")

        // Requests.
        let exchange = SupabaseRequest.exchangeCode(config: config, code: "c", verifier: "v")
        let exchangeBody = (try? JSONSerialization.jsonObject(with: exchange.httpBody ?? Data())) as? [String: String]
        check(exchange.httpMethod == "POST" && exchange.url?.absoluteString == "https://demo.supabase.co/auth/v1/token?grant_type=pkce"
              && exchangeBody == ["auth_code": "c", "code_verifier": "v"] && exchange.value(forHTTPHeaderField: "apikey") == "sb_publishable_x"
              && exchange.value(forHTTPHeaderField: "Authorization") == nil,
              "account: code exchange with the publishable key and no user token")
        let refresh = SupabaseRequest.refresh(config: config, refreshToken: "rt")
        check(refresh.url?.query == "grant_type=refresh_token"
              && (try? JSONSerialization.jsonObject(with: refresh.httpBody ?? Data())) as? [String: String] == ["refresh_token": "rt"],
              "account: refresh request")
        let upsert = SupabaseRequest.upsertProfile(config: config, row: ["id": "u"], accessToken: "tok")
        check(upsert.url?.path == "/rest/v1/profiles" && upsert.url?.query == "on_conflict=id"
              && upsert.value(forHTTPHeaderField: "Prefer")?.contains("resolution=merge-duplicates") == true
              && upsert.value(forHTTPHeaderField: "Authorization") == "Bearer tok"
              && upsert.value(forHTTPHeaderField: "apikey") == "sb_publishable_x"
              && upsert.value(forHTTPHeaderField: "Content-Type") == "application/json",
              "account: profile upsert merges on id with the user's token")
        let fetch = SupabaseRequest.fetchProfile(config: config, userID: "u-1", accessToken: "tok")
        check(fetch.httpMethod == "GET" && query(fetch.url!)["id"] == "eq.u-1" && query(fetch.url!)["select"]?.contains("consent_text_version") == true,
              "account: profile read filtered to the own id")
        check(SupabaseRequest.deleteAccount(config: config, accessToken: "tok").url?.path == "/rest/v1/rpc/delete_my_account"
              && SupabaseRequest.insertConsentLog(config: config, row: [:], accessToken: "tok").url?.path == "/rest/v1/consent_log"
              && SupabaseRequest.logout(config: config, accessToken: "tok").url?.query == "scope=local",
              "account: delete, consent log and sign-out endpoints")

        // Payloads.
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let profile = AccountPayload.profile(userID: "u", fullName: "Jana", appVersion: "1.2", now: now)
        check(Set(profile.keys) == ["id", "full_name", "app_version", "last_seen_at"]
              && AccountPayload.profile(userID: "u", fullName: nil, appVersion: "1.2", now: now)["full_name"] == nil,
              "account: profile payload sends no e-mail or provider (the database fills them)")
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        check(iso.date(from: AccountPayload.timestamp(now)) == now, "account: timestamps are ISO 8601")
        let pending = PendingConsent(userID: "u", granted: false, at: now, textVersion: ConsentText.version,
                                     textShown: ConsentText.checkbox + "\n" + ConsentText.info, appVersion: "1.2")
        let log = AccountPayload.consentLog(pending)
        check(Set(log.keys) == ["user_id", "granted", "text_version", "text_shown", "app_version", "created_at"]
              && log["granted"] as? Bool == false && (log["text_shown"] as? String)?.hasPrefix(ConsentText.checkbox) == true,
              "account: consent log row with the exact text shown, withdrawal as granted false")
        check(log["created_at"] as? String == AccountPayload.timestamp(now)
              && log["created_at"] as? String == AccountPayload.consentProfile(pending)["marketing_consent_at"] as? String,
              "account: consent log keeps the time of the answer, as the profile does")
        let consentProfile = AccountPayload.consentProfile(pending)
        check(Set(consentProfile.keys) == ["id", "marketing_consent", "marketing_consent_at", "consent_text_version"]
              && consentProfile["consent_text_version"] as? String == ConsentText.version,
              "account: consent on the profile with its time and text version")
        check(String(data: AccountPayload.json(["b": 1, "a": true]), encoding: .utf8) == #"{"a":true,"b":1}"#,
              "account: JSON bodies keep booleans and numbers")
        check(PendingConsent(userID: "u", granted: true, at: now, textVersion: "v", textShown: "t", appVersion: "1")
              != PendingConsent(userID: "u", granted: false, at: now, textVersion: "v", textShown: "t", appVersion: "1"),
              "account: pending consent answers are told apart")

        // The queue of unsent answers and the consent shown.
        let mine = PendingConsent(userID: "u", granted: false, at: now, textVersion: "v", textShown: "t", appVersion: "1")
        let theirs = PendingConsent(userID: "x", granted: true, at: now, textVersion: "v", textShown: "t", appVersion: "1")
        check(ConsentSync.pendingAfterSignOut([mine, theirs], userID: "u", deleted: false) == [mine, theirs]
              && ConsentSync.pendingAfterSignOut([mine, theirs], userID: "u", deleted: true) == [theirs],
              "account: a sign-out keeps an unsent withdrawal; only a deleted account drops it")
        func row(_ granted: Bool?, _ version: String?) -> ProfileRow {
            ProfileRow(marketing_consent: granted, consent_text_version: version, email: nil, provider: nil, full_name: nil)
        }
        let localOff = LocalConsent(granted: false, textVersion: ConsentText.version)
        check(ConsentSync.resolve(local: localOff, server: row(true, ConsentText.version), hasPending: false)
              == LocalConsent(granted: true, textVersion: ConsentText.version)
              && ConsentSync.resolve(local: localOff, server: row(true, ConsentText.version), hasPending: true) == localOff
              && ConsentSync.resolve(local: nil, server: row(false, "old"), hasPending: false) == LocalConsent(granted: false, textVersion: "old")
              && ConsentSync.resolve(local: localOff, server: row(nil, nil), hasPending: false) == nil
              && ConsentSync.resolve(local: localOff, server: nil, hasPending: false) == localOff,
              "account: the server's consent wins unless an answer here is still unsent")
        check(!ConsentText.isAnswered(nil)
              && ConsentText.isAnswered(LocalConsent(granted: true, textVersion: ConsentText.version))
              && !ConsentText.isAnswered(LocalConsent(granted: true, textVersion: "marketing-old"))
              && ConsentText.isAnswered(LocalConsent(granted: false, textVersion: "marketing-old")),
              "account: a consent given to an older wording is asked for again, a refusal is not")
        check(AccountError.from(message: "Error getting user email from external provider", provider: .facebook) == .missingEmail
              && AccountError.deleteFailed("HTTP 500").errorDescription != AccountError.server("HTTP 500").errorDescription,
              "account: a missing e-mail and a failed deletion get their own message")

        // The gate.
        typealias G = AccountGate
        let none: [String: String] = [:]
        check(G.decide(configured: false, bundled: true, environment: none, arguments: [], session: .signedOut, busy: false) == .open(required: false),
              "account gate: no configuration, no sign-in (development build)")
        check(G.decide(configured: true, bundled: false, environment: none, arguments: [], session: .signedOut, busy: false) == .open(required: false)
              && !G.isRequired(configured: true, bundled: false, environment: none, arguments: ["Dictum"]),
              "account gate: the bare swift build binary never signs in (no Keychain, no network)")
        // verify-install runs this self test inside the packaged app: a harness never signs in, bundled or not.
        check(!G.isRequired(configured: true, bundled: true, environment: ["DICTUM_SELFTEST": "1"], arguments: []),
              "account gate: the self test never signs in, bundled or not")
        for variable in ["DICTUM_SELFTEST", "DICTUM_RENDER_UI", "DICTUM_EVAL", "DICTUM_REPROCESS"] {
            check(G.decide(configured: true, bundled: true, environment: [variable: "1"], arguments: [], session: .signedOut, busy: false) == .open(required: false),
                  "account gate: \(variable) never asks to sign in")
        }
        check(G.decide(configured: true, bundled: true, environment: none, arguments: ["Dictum", "--mcp"], session: .signedOut, busy: false) == .open(required: false),
              "account gate: the Claude connector helper never asks to sign in")
        check(G.decide(configured: true, bundled: true, environment: none, arguments: [], session: .unknown, busy: false) == .loading
              && G.decide(configured: true, bundled: true, environment: none, arguments: [], session: .signedOut, busy: false) == .signIn
              && G.decide(configured: true, bundled: true, environment: none, arguments: [], session: .signedIn(consentAnswered: false), busy: false) == .consent
              && G.decide(configured: true, bundled: true, environment: none, arguments: [], session: .signedIn(consentAnswered: true), busy: false) == .open(required: true),
              "account gate: loading, sign-in, consent, then the app")
        check(G.decide(configured: true, bundled: true, environment: none, arguments: [], session: .signedOut, busy: true) == .open(required: true),
              "account gate: a running recording keeps its window after a sign-out")
        check(!G.isRequired(configured: true, bundled: true, environment: ["DICTUM_SELFTEST": "1"], arguments: [])
              && G.isRequired(configured: true, bundled: true, environment: ["HOME": "/u"], arguments: ["Dictum"]),
              "account gate: required only for the packaged app itself")
        let store = AccountStore(config: config, bundled: true, environment: ["DICTUM_SELFTEST": "1"], arguments: [])
        check(!store.isRequired && store.allowsUse, "account: the self test's own store needs no sign-in and reads nothing")
        let devStore = AccountStore(config: config, bundled: false, environment: none, arguments: ["Dictum"])
        check(!devStore.isRequired && devStore.allowsUse, "account: the development binary's store needs no sign-in")

        // Wording.
        check(!PrivacyContact.controller.contains("[") && PrivacyContact.email.contains("@")
              && PrivacyContact.policyURL.scheme == "https" && PrivacyContact.policyURL.lastPathComponent == "privacy.html",
              "account: the privacy contact is filled in and the policy is on the website")
        let keys = [ConsentText.checkbox, ConsentText.info, "Přihlas se do Dicta", "Pokračovat přes %@",
                    "Nahrávky a přepisy zůstávají v tvém Macu. Ukládáme jen e-mail, jméno a souhlas.",
                    "Pro první přihlášení je potřeba internet.", "Přihlášení přes %@ zatím není zapnuté. Zkus jinou možnost.",
                    "Zásady ochrany osobních údajů", "Vítej v Dictu", "Účet: %@", "Nikdo není přihlášený.",
                    "Poskytovatel nesdělil e-mail. Povol sdílení e-mailu nebo zvol jinou možnost.", "Smazání účtu selhalo: %@",
                    "Klíčenka není dostupná", "Zkusit znovu", "Zrušit",
                    "Dictum nemůže načíst tvoje přihlášení z Klíčenky macOS. Odemkni ji nebo povol přístup a zkus to znovu.", "Marketingová sdělení",
                    "Smazat účet…", "Smazat účet Dicta?", "Přihlásit se do Dicta…", "Účet Dicta", "Odhlášení a smazání",
                    "Přihlášení vypršelo. Přihlas se prosím znovu.", "Účet je smazaný. Nahrávky a přepisy zůstaly v tomto Macu.",
                    "Změna je uložená v Macu a odešle se, až bude připojení.", "Dokonči přihlášení v okně prohlížeče…",
                    "Stačí jednou. Potom Dictum funguje i bez internetu."]
        let missing = keys.filter { !L10n.hasEnglish($0) }
        check(missing.isEmpty, "account: strings have English \(missing)")
    }

    static func localizationCoverage() {
        let previous = UserDefaults.standard.string(forKey: "appLanguage")
        UserDefaults.standard.set("en", forKey: "appLanguage")
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: "appLanguage") }
            else { UserDefaults.standard.removeObject(forKey: "appLanguage") }
        }
        let untranslated = AppSection.allCases.map(\.title).filter { L10n.t($0) == $0 }
            + Transforms.defaults.map(\.name).filter { L10n.t($0) == $0 }
            + WritingStyle.allCases.map(\.title).filter { $0.contains("á") || $0.contains("ý") }
        check(untranslated.isEmpty, "sections, transforms and styles have English names \(untranslated)")
    }

    static func titleFillers() {
        let md = "**Osoba 1** _00:10_: Myslím, že přesně tohle zároveň potřebujeme.\n**Já** _00:20_: Takže rozumím, eshop a newsletter jsou priorita.\n**Osoba 1** _00:30_: Eshop je důležitý, newsletter pošlu zítra.\n"
        let name = RuleSummarizer.title(transcript: md) ?? ""
        check(!name.lowercased().contains("myslím") && !name.lowercased().contains("přesně") && !name.lowercased().contains("zároveň"),
              "title does not take filler words (\(name))")
    }

    /// Silence and keyboard-noise output is dropped; real speech with the same words is kept when loud.
    static func dictationNoise() {
        let quiet = [Float](repeating: 0.001, count: 16_000)
        let speech = (0..<16_000).map { Float(sin(Double($0) * 0.1)) * 0.2 }
        check(DictationNoise.isNoise("Thank you.", samples: quiet), "\"Thank you.\" on a quiet clip is dropped")
        check(!DictationNoise.isNoise("Thank you.", samples: speech), "\"Thank you.\" said loud is kept")
        check(DictationNoise.isNoise("[klávesnice]", samples: speech), "keyboard sound tag is dropped")
        check(DictationNoise.isNoise("*klik*", samples: quiet), "asterisk sound tag is dropped")
        check(!DictationNoise.isNoise("Pošli mi to [zítra]", samples: speech), "sentence with brackets is kept")
        check(!DictationNoise.isNoise("Zavolej Petrovi zítra ráno.", samples: quiet), "ordinary words on a quiet clip are kept")
        check(DictationNoise.rms([]) == 0, "rms of empty clip is 0")
    }

    /// Changing the dictation key replaces the old one; other actions keep adding keys.
    /// Objective-C exceptions must be caught before they unwind through Swift code (see Recorder.startEngine).
    /// Search snippets, questions across meetings, summary reading time, names made by the rules.
    /// Automatic Ollama install and model download: when it runs, what it waits for, where the server binary is,
    /// and that the signing requirement pinning Ollama's team parses and rejects other signers.
    static func ollamaAutoSetup() {
        typealias I = OllamaInstaller
        check(I.shouldAutoInstall(installed: false, running: false, cliPresent: false, enabled: true, autoOn: true),
              "ollama auto: installs when missing, not running, switched on")
        check(!I.shouldAutoInstall(installed: true, running: false, cliPresent: false, enabled: true, autoOn: true)
              && !I.shouldAutoInstall(installed: false, running: true, cliPresent: false, enabled: true, autoOn: true),
              "ollama auto: no install over an app or a running server (Homebrew)")
        check(!I.shouldAutoInstall(installed: false, running: false, cliPresent: true, enabled: true, autoOn: true),
              "ollama auto: no second Ollama next to a Homebrew CLI whose server is not running")
        check(I.cliPresent(paths: ["/a/ollama", "/b/ollama"], isExecutable: { $0 == "/b/ollama" })
              && !I.cliPresent(paths: ["/a/ollama"], isExecutable: { _ in false })
              && I.cliPaths.contains("/opt/homebrew/bin/ollama") && I.cliPaths.contains("/usr/local/bin/ollama"),
              "ollama auto: Homebrew CLI detected in its usual places")
        check(!I.shouldAutoInstall(installed: false, running: false, cliPresent: false, enabled: false, autoOn: true)
              && !I.shouldAutoInstall(installed: false, running: false, cliPresent: false, enabled: true, autoOn: false),
              "ollama auto: no install when Ollama or the automatic setup is off")
        func pull(_ models: [String], _ model: String = "gemma3:4b", installed: Bool = true, running: Bool = true,
                  enabled: Bool = true, autoOn: Bool = true, pulling: Bool = false) -> Bool {
            I.shouldAutoPull(models: models, model: model, installed: installed, running: running, enabled: enabled,
                             autoOn: autoOn, pulling: pulling)
        }
        check(pull(["llama3:8b"]), "ollama auto: pulls a missing model")
        check(!pull(["gemma3:4b"]) && !pull(["mistral:latest"], "mistral"),
              "ollama auto: no pull when the model is there (also as :latest)")
        check(!pull([], running: false) && !pull([], pulling: true) && !pull([], enabled: false) && !pull([], autoOn: false),
              "ollama auto: no pull without a server, during a pull or when switched off")
        check(!pull([], installed: false, running: true),
              "ollama auto: no pull into a server without the app (Dictum would never use that model)")
        check(!I.hasModel(["gemma3:4b-it-qat"], "gemma3:4b") && !I.hasModel(["gemma3:latest"], "gemma3:4b"),
              "ollama auto: a different tag is not the model")
        let plenty: Int64 = 50_000_000_000
        func gate(busy: Bool = false, whisper: Bool = true, online: Bool = true, expensive: Bool = false,
                  constrained: Bool = false, free: Int64? = plenty) -> I.Gate {
            I.gate(busy: busy, whisperReady: whisper, online: online, expensive: expensive, constrained: constrained, freeBytes: free)
        }
        check(gate() == .go, "ollama gate: idle Mac on normal network goes")
        check(I.isAlreadyReady(installed: true, hasModel: true), "ollama auto: app and model installed is ready before any gate")
        check(!I.isAlreadyReady(installed: true, hasModel: false) && !I.isAlreadyReady(installed: false, hasModel: true),
              "ollama auto: the app without the model, or a model without the app, still needs the setup")
        check(gate(busy: true) == .busy && gate(busy: true, online: false) == .busy,
              "ollama gate: waits while recording or dictating")
        check(gate(whisper: false) == .whisperLoading, "ollama gate: waits for the Whisper download")
        check(gate(online: false) == .offline && gate(online: false, expensive: true) == .offline,
              "ollama gate: waits offline (a wait, not a failure)")
        check(gate(expensive: true) == .meteredNetwork && gate(constrained: true) == .meteredNetwork,
              "ollama gate: waits on a hotspot or Low Data network")
        check(gate(free: 7_000_000_000) == .lowDisk && gate(free: nil) == .go,
              "ollama gate: skips under 8 GB free, unknown space allowed")
        check(I.isTransient(URLError(.notConnectedToInternet)) && I.isTransient(URLError(.networkConnectionLost))
              && I.isTransient(URLError(.timedOut)) && !I.isTransient(URLError(.badServerResponse))
              && !I.isTransient(I.InstallError.signature(-1)),
              "ollama auto: a dropped connection retries next minute, other errors wait")
        check(I.isAllowedDownloadURL(URL(string: "https://ollama.com/download/Ollama-darwin.zip"))
              && I.isAllowedDownloadURL(URL(string: "https://github.com/ollama/ollama/releases/download/v1/Ollama-darwin.zip"))
              && I.isAllowedDownloadURL(URL(string: "https://release-assets.githubusercontent.com/x"))
              && I.isAllowedDownloadURL(URL(string: "https://objects.githubusercontent.com/x")),
              "ollama download: ollama.com and GitHub release hosts allowed")
        check(!I.isAllowedDownloadURL(URL(string: "http://github.com/x")) && !I.isAllowedDownloadURL(URL(string: "https://evil.example/x"))
              && !I.isAllowedDownloadURL(URL(string: "https://github.com.evil.example/x")) && !I.isAllowedDownloadURL(nil),
              "ollama download: plain http and other hosts refused")
        check(I.maximumDownloadBytes <= 2_000_000_000, "ollama download capped at 2 GB")
        check(I.isExpectedArchive(["Ollama.app"]) && I.isExpectedArchive(["__MACOSX", "Ollama.app"])
              && !I.isExpectedArchive(["Ollama.app", "other"]) && !I.isExpectedArchive([]),
              "ollama archive: only Ollama.app accepted")
        let now = Date()
        check(I.isRetryDue(now: now, lastFailure: nil)
              && !I.isRetryDue(now: now, lastFailure: now.addingTimeInterval(-3_600))
              && I.isRetryDue(now: now, lastFailure: now.addingTimeInterval(-6 * 3_600 - 1))
              && I.isRetryDue(now: now, lastFailure: now.addingTimeInterval(3_600)),
              "ollama auto: a failure waits 6 hours, never a tight loop")
        let app = URL(fileURLWithPath: "/Users/x/Applications/Ollama.app")
        check(I.serverBinary(in: app, isExecutable: { $0.hasSuffix("Contents/Resources/ollama") })?.path
              == "/Users/x/Applications/Ollama.app/Contents/Resources/ollama",
              "ollama server binary found in Contents/Resources")
        check(I.serverBinary(in: app, candidates: ["a/ollama", "b/ollama"], isExecutable: { $0.hasSuffix("b/ollama") })?.path
              == "/Users/x/Applications/Ollama.app/b/ollama"
              && I.serverBinary(in: app, isExecutable: { _ in false }) == nil,
              "ollama server binary: first executable candidate, nil when none")
        check(!I.binaryCandidates.contains { $0.lowercased().hasPrefix("contents/macos") },
              "ollama server binary never taken from Contents/MacOS (the app window)")
        let models = URL(fileURLWithPath: "/m")
        check(I.manifestURL(for: "gemma3:4b", modelsFolder: models)?.path == "/m/manifests/registry.ollama.ai/library/gemma3/4b"
              && I.manifestURL(for: "mistral", modelsFolder: models)?.path == "/m/manifests/registry.ollama.ai/library/mistral/latest"
              && I.manifestURL(for: "user/model:q4", modelsFolder: models)?.path == "/m/manifests/registry.ollama.ai/user/model/q4"
              && I.manifestURL(for: "hf.co/a/b:Q4_K_M", modelsFolder: models)?.path == "/m/manifests/hf.co/a/b/Q4_K_M",
              "ollama model manifest path from the model name")
        check(I.manifestURL(for: "", modelsFolder: models) == nil && I.manifestURL(for: "../x", modelsFolder: models) == nil,
              "ollama model manifest: empty or odd names give none")
        check(I.requirementCompiles() && I.signingRequirement.contains("\"\(I.teamID)\"") && I.teamID == "3MU9H2V9Y9",
              "ollama signing requirement parses and pins team 3MU9H2V9Y9")
        check(I.signingRequirement.hasSuffix(" and notarized") && I.signingRequirement.hasPrefix(I.teamRequirement)
              && I.installFlags.contains(.enforceRevocationChecks) && !I.installFlags.contains(.noNetworkAccess)
              && I.localFlags.contains(.noNetworkAccess),
              "ollama download must be notarized and revocation-checked; the start check works offline")
        let job = OllamaServerProcess.jobDescription(binary: URL(fileURLWithPath: "/u/Applications/Ollama.app/Contents/Resources/ollama"),
                                                     home: "/u", modelsFolder: nil, log: "/u/log")
        let jobEnvironment = job["EnvironmentVariables"] as? [String: String] ?? [:]
        check(job["ProgramArguments"] as? [String] == ["/u/Applications/Ollama.app/Contents/Resources/ollama", "serve"]
              && jobEnvironment == ["HOME": "/u", "PATH": "/usr/bin:/bin", "LLAMA_ARG_CACHE_RAM": "0"]
              && job["KeepAlive"] as? Bool == false && job["Label"] as? String == OllamaServerProcess.label
              && (try? PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0)) != nil,
              "ollama server runs as its own launchd job with a minimal environment")
        let jobModels = OllamaServerProcess.jobDescription(binary: URL(fileURLWithPath: "/b"), home: "/u", modelsFolder: "/m", log: "/l")
        check((jobModels["EnvironmentVariables"] as? [String: String])?["OLLAMA_MODELS"] == "/m",
              "ollama server job keeps OLLAMA_MODELS")
        check(I.signatureStatus(URL(fileURLWithPath: "/System/Applications/Calculator.app")) != errSecSuccess
              && I.signatureStatus(URL(fileURLWithPath: "/nonexistent/Ollama.app")) != errSecSuccess,
              "ollama signature check rejects another signer and a missing app")
        check(I.downloadURL.scheme == "https" && I.downloadURL.host == "ollama.com", "ollama download over https from ollama.com")
        check(I.Phase.downloading(0.5).isActive && I.Phase.verifying.isActive && !I.Phase.idle.isActive
              && !I.Phase.failed("x").isActive && I.Phase.idle.label == nil,
              "ollama install phases: active while working, not when idle or failed")
        let previous = UserDefaults.standard.string(forKey: "appLanguage")
        UserDefaults.standard.set("en", forKey: "appLanguage")
        let keys = ["Automaticky nainstalovat Ollamu a stáhnout model", "Stahuji model pro souhrny (3,3 GB)",
                    "Model pro souhrny je připravený", "Instaluji Ollamu…", "Stahuji Ollamu: %d %%", "Stahuje se…",
                    "Čeká na připojení k internetu.", "Čeká na jinou síť než mobilní data.",
                    "Na disku je málo místa, model potřebuje asi 8 GB.", "Zkusí to znovu za pár hodin nebo po dalším spuštění.",
                    "server vrátil HTTP %d", "v archivu chybí Ollama.app", "stažená aplikace nemá podpis vývojáře Ollama (%d)",
                    "Model %@ se ještě stahuje (Nastavení → Propojení).",
                    "Lokální model se nespustil. Dictum to zkusí znovu při dalším souhrnu."]
        let missing = keys.filter { L10n.t($0) == $0 }
        if let previous { UserDefaults.standard.set(previous, forKey: "appLanguage") }
        else { UserDefaults.standard.removeObject(forKey: "appLanguage") }
        check(missing.isEmpty, "ollama auto setup strings have English \(missing)")
    }

    /// Local model (Ollama): reasoning block removed, long transcripts split to fit the context window.
    static func localModel() {
        check(OllamaConnector.stripThinking("<think>úvaha</think>\nNázev schůzky") == "\nNázev schůzky",
              "local model: <think> block removed from the answer")
        check(OllamaConnector.stripThinking("Bez úvahy") == "Bez úvahy", "local model: answer without <think> unchanged")
        let line = "**Jan** _00:01_: " + String(repeating: "slovo ", count: 50)
        let lines = Array(repeating: line, count: 400)
        let chunks = MeetingSummarizer.chunked(lines, limit: OllamaConnector.chunkLimit)
        check(chunks.count > 1 && chunks.allSatisfy { $0.joined(separator: "\n").count <= OllamaConnector.chunkLimit + line.count }
              && chunks.flatMap { $0 }.count == lines.count,
              "local model: long transcript split into parts that fit, no line lost")
        check(!MeetingSummarizer.hasEnoughContent("# Zkouška\n\n**Osoba 1** _00:03_: 1, 2 zkouška.\n")
              && MeetingSummarizer.hasEnoughContent("""
              **Jan** _00:11_: Kampaň na teaser spustíme v pondělí pro zákazníky v Německu.
              **Eva** _00:20_: Rozpočet ještě musí schválit finance, odhaduji to na příští týden.
              **Jan** _00:31_: Texty do e-mailu připraví agentura, překlady pošleme do Phrase.
              **Eva** _00:45_: Segment vezmeme z loňské akce, jen vyřadíme lidi bez souhlasu s marketingem.
              **Jan** _01:02_: Reporting nastavíme stejně jako u Black Friday, denní export do tabulky.
              **Eva** _01:15_: Na konci měsíce vyhodnotíme konverze a rozhodneme o druhé vlně kampaně.
              """),
              "local model: microphone test gets no summary, a real meeting does")
        let labels = MeetingSummarizer.normalized("Úvod.\n## Téma\n- **Odrážka 3:** Petr chtěl kratší e-maily.\n## Další kroky\n- **Jan** – Revize textu. Termín: neurčitý.\n- **Eva** – Obrázky (deadline neurčeno)\n- **Roman** – Obrázky. Termín: do týdne.")
        check(labels.contains("\n- Petr chtěl kratší e-maily.") && labels.contains("- **Jan** – Revize textu\n")
              && labels.contains("- **Eva** – Obrázky\n") && labels.contains("Termín: do týdne."),
              "local model: copied labels and empty deadlines removed, real deadline kept")
        // Clean-up against the transcript: speakers Já, Jitka Kolarova, Osoba 2; "Petr" said twice, "Han" once.
        let speech = MeetingSummarizer.meetingLines("""
        **Já** _00:01_: Petr říkal, že to pošle zítra, a Petr to ví. Ich heiße Han, to je jen věta ze cvičení.
        **Jitka Kolarova** _00:05_: Jirko, prosím tě, zjisti cenu a pošli mi ji do pátku. Potřebuju ji kvůli rozpočtu na příští rok, jinak to finance neschválí a celá akce se posune o měsíc.
        **Osoba 2** _00:09_: Thank you.
        **Osoba 3** _00:12_: Kampaň na teaser spustíme v pondělí, product cards jsou podle jazyka. Texty pro všechny trhy už máme hotové, chybí jen jedna jazyková verze a schválení od oddělení compliance.
        """)
        check(!speech.contains { $0.speaker == "Osoba 2" }, "summary input: speaker with only 'Thank you' left out")
        let evidence = MeetingSummarizer.Evidence(lines: speech, participants: ["Kateřina Šimková"], notes: "", userName: "Jiří Novák")
        let tidy = MeetingSummarizer.cleaned("""
        Úvod první. Druhá věta. Třetí věta. Čtvrtá věta navíc.
        ## Product Cards a Jazykové Varianty
        - Karty jsou podle jazyka, ne podle země.
        - **Úkol:** Jitka Kolarova – zkontrolovat kampaň
        ## Další Kroky:
        - **Petr Novák:** poslat podklady
        - **Adam Král** – připravit nabídku
        - **Han** - upravit tabuli
        - **Jirko** – zjistit cenu, Termín: do pátku
        - **Tým** – koordinovat komunikaci se všemi
        - **Osoba 3** – spustit kampaň. Termín: 15.12.2023
        - Kateřina Šimková – poslat report
        ## Další kroky
        - **Já** – zjistit cenu, Termín: do pátku
        """, evidence: evidence)
        check(tidy.hasPrefix("Úvod první. Druhá věta. Třetí věta.\n") && tidy.contains("## Product cards a jazykové varianty"),
              "summary clean-up: three overview sentences, heading in sentence case")
        // Lines compared as Swift strings (canonical equivalence: "ň" may be stored precomposed or decomposed).
        check(tidy.components(separatedBy: "## Další kroky").count == 2
              && tidy.split(separator: "\n").contains { $0 == "- **Osoba 3** – spustit kampaň" } && !tidy.contains("15.12"),
              "summary clean-up: one next-steps section at the end, unsaid deadline removed")
        check(tidy.contains("- **Petr** – poslat podklady") && tidy.contains("- **Tým** – připravit nabídku")
              && tidy.contains("- **Tým** – upravit tabuli") && tidy.contains("- **Já** – zjistit cenu, Termín: do pátku")
              && !tidy.contains("koordinovat") && !tidy.contains("Kateřina"),
              "summary clean-up: invented and once-said owners replaced, vocative of the user is Já, filler task out")
        check(tidy.contains("- **Jitka Kolarova** – zkontrolovat kampaň") && tidy.components(separatedBy: "zjistit cenu").count == 2,
              "summary clean-up: task from a topic moved to next steps, repeated task kept once")
        check(MeetingSummarizer.cleaned("Úvod.\n## Téma\n- fakt", evidence: evidence).hasSuffix("## Další kroky\n- Žádné úkoly nezazněly."),
              "summary clean-up: no tasks gives the explicit line")
        check(MeetingSummarizer.plainLine("**Jan Novák** _82:15_: Pošlu to zítra.") == "Jan Novák: Pošlu to zítra.",
              "local model: transcript line sent without bold marks and time")
        let even = MeetingSummarizer.evenLimit(Array(repeating: String(repeating: "a", count: 999), count: 67), limit: 60_000)
        check(even < 40_000 && even > 33_000, "local model: 67 000 characters split into two even parts")
        let raw = "## Shrnutí schůzky\n\nÚvod. Zde je shrnutí bodů:\n\n**Shrnutí (2–3 věty)**\n\n## Sekce\n### Téma (5–7 sekcí)\n\n*   **Bod:** text\n    *   pod\n## Další kroky:\n\n**Jan** – úkol\n- **Jan** –  úkol"
        let fixed = MeetingSummarizer.normalized(raw)
        check(fixed.hasPrefix("Úvod.\n") && !fixed.contains("Sekce") && !fixed.contains("Shrnutí") && !fixed.contains("(5") && fixed.contains("\n## Téma") && fixed.contains("- **Bod:** text") && fixed.contains("\n  - pod")
              && fixed.contains("- **Jan** – úkol") && fixed.contains("## Další kroky\n") && fixed.components(separatedBy: "úkol").count == 2,
              "local model: summary normalized (no overview heading, - bullets, next steps as bullets)")
    }

    static func meetingLibrary() {
        let line = "**Jitka Kolarova** _00:11_: Protože beru v potaz zákazníky, kteří si aktivovali teaser a už ho teďko mají rozběhlej."
        let cut = AppModel.snippet(line, query: "TEASER", radius: 10)
        check(cut?.contains("teaser") == true && cut?.hasPrefix("…") == true && cut?.contains("**") == false,
              "search snippet: case ignored, cut around the match, no Markdown")
        check(AppModel.snippet(line, query: "zakazniky") != nil, "search snippet: diacritics ignored")
        check(AppModel.snippet(line, query: "Black Friday") == nil, "search snippet: no match gives nil")

        let stems = MeetingSearch.topicStems("Co jsme se dohodli o kampaních na Black Friday?")
        check(stems == ["kampa", "black", "frida"], "question words: stems, stop words and words about meetings dropped (\(stems))")
        check(MeetingSearch.topicStems("schůzky") == ["schuz"] && MeetingSearch.topicStems("schůzka o rozpočtu") == ["rozpo"],
              "question words: a word about meetings counts only when nothing else is asked")
        let starts = MeetingSearch.wordStarts("Kampaněmi jsme řešili web")
        check(starts.contains("kampa") && starts.contains("kam") && starts.contains("web") && !starts.contains("kampan")
              && MeetingSearch.covered(["kampa", "web", "rozpo"], in: starts) == 2,
              "topic search: word starts of 2 to 5 letters, looked up per stem")
        let older = AppModel.LibrarySource(title: "Kampaně", date: Date(timeIntervalSince1970: 1_000), transcript:
            "**Jan** _00:01_: Kampaň na Black Friday spustíme v pondělí.\n**Jitka** _00:05_: Počasí je dnes hezké.", summary: "")
        let newer = AppModel.LibrarySource(title: "Rozpočet", date: Date(timeIntervalSince1970: 2_000), transcript:
            "**Petr** _00:01_: Rozpočet na příští rok schválíme v prosinci.", summary: "")
        let context = AppModel.libraryContext(question: "Kdy spustíme kampaň na Black Friday?", sources: [newer, older])
        check(context.hasPrefix("### Kampaně"), "questions across meetings: the meeting that matches comes first")
        check(context.contains("spustíme v pondělí") && !context.contains("Počasí"), "questions across meetings: only matching lines are sent")
        check(AppModel.libraryContext(question: "Kdy spustíme kampaň?", sources: [newer, older], limit: 60).count <= 60,
              "questions across meetings: the context respects its limit")
        check(!context.contains("Rozpočet"), "questions across meetings: unrelated meetings stay out when some match")
        // An older meeting with every topic word beats newer ones with one of them.
        let topic = AppModel.LibrarySource(title: "Plán", date: Date(timeIntervalSince1970: 500), transcript:
            "**Eva** _00:01_: Rozpočet kampaně na Black Friday je hotový.", summary: "")
        let noise = (0..<20).map { i in AppModel.LibrarySource(title: "Porada \(i)", date: Date(timeIntervalSince1970: Double(3_000 + i)),
            transcript: "**Jan** _00:01_: Rozpočet na nábytek.", summary: "Shrnutí: řešili jsme schůzky.") }
        let ranked = AppModel.libraryContext(question: "Jaký byl rozpočet kampaně na Black Friday na schůzce?", sources: noise + [topic])
        check(ranked.hasPrefix("### Plán") && !ranked.contains("Porada"),
              "questions across meetings: the meeting with all topic words first, meetings with one of four left out")
        let broad = AppModel.libraryContext(question: "Co je nového?", sources: [older, newer])
        check(broad.hasPrefix("### Rozpočet") && broad.contains("### Kampaně"),
              "questions across meetings: a question with no topic gets the newest meetings")
        check(AppModel.libraryContext(question: "rozpočet", sources: noise, maxMeetings: 3).components(separatedBy: "### ").count == 4,
              "questions across meetings: at most maxMeetings meetings")

        // Weighted questions: rare words weigh more, words together more, whole summaries stay out.
        let rareText = "**Petr** _00:10_: Media streaming package v listopadu spuštěný.\n**Jan** _00:15_: Dobře."
        let commonText = "**Eva** _00:01_: Kampaně jsou nastavené automaticky, jak jsou.\n**Jan** _00:05_: Jo."
        var askSources = (0..<12).map { i in AppModel.LibrarySource(title: "Kampaně \(i)", date: Date(timeIntervalSince1970: Double(5_000 + i)),
            transcript: commonText, summary: "## Shrnutí\n- Kampaně jsou nastavené, jak jsou.\n- Nesouvisející věc o rozpočtu.",
            url: URL(fileURLWithPath: "/tmp/k\(i).md")) }
        askSources.append(AppModel.LibrarySource(title: "Status", date: Date(timeIntervalSince1970: 100), transcript: rareText,
            summary: "", url: URL(fileURLWithPath: "/tmp/status.md")))
        var weighted = MeetingSearch.Query("jak jsou nastavené automatické kampaně na media streaming package")
        weighted.weigh(askSources.map { MeetingSearch.wordStarts($0.title + "\n" + $0.transcript + "\n" + $0.summary) })
        check((weighted.weights["strea"] ?? 0) > 5 * (weighted.weights["kampa"] ?? 1),
              "question weights: a word of one meeting weighs far more than a word of every meeting")
        check(weighted.matches("Media streaming package v listopadu spuštěný.") && !weighted.matches("Kampaně jsou nastavené automaticky."),
              "question weights: the line with the rare words answers, the line with only common words does not")
        check(weighted.score("media streaming package") > weighted.score("package of media, later streaming"),
              "question weights: words together score more than the same words apart")
        let excerptsFound = AppModel.libraryExcerpts(question: "jak jsou nastavené automatické kampaně na media streaming package",
                                                     sources: askSources)
        check(excerptsFound.direct && excerptsFound.excerpts.first?.title == "Status"
              && excerptsFound.excerpts.first?.text.hasPrefix("Media streaming package") == true,
              "question across meetings: the rare topic's line is the first source")
        check(!excerptsFound.text.contains("rozpočtu") && excerptsFound.text.contains("[1] Status"),
              "question across meetings: numbered excerpts, no whole summaries of other meetings")
        check(excerptsFound.text.contains("Jan (00:15): Dobře."), "question across meetings: an excerpt keeps the next line for context")
        let excerptsBroad = AppModel.libraryExcerpts(question: "co je nového?", sources: askSources)
        check(!excerptsBroad.direct && excerptsBroad.excerpts.first?.title == "Kampaně 11",
              "question across meetings: nothing matches, the newest summaries stand in")
        let capped = AppModel.libraryExcerpts(question: "kampaně", sources: askSources, maxExcerpts: 5, perMeeting: 1)
        check(capped.excerpts.count == 5 && Set(capped.excerpts.map(\.url)).count == 5,
              "question across meetings: at most maxExcerpts sources, perMeeting from one meeting")
        check(AppModel.libraryExcerpts(question: "kampaně", sources: askSources, limit: 300).text.count <= 300,
              "question across meetings: the excerpts respect their limit")
        check(AppModel.cleanedLibraryAnswer("Běží od listopadu [2][31].\nVe schůzkách jsem odpověď nenašel.", excerpts: 3)
              == "Běží od listopadu [2].",
              "question answer: citations of excerpts not sent go, a stray 'nothing found' after an answer goes")
        check(AppModel.cleanedLibraryAnswer("Ve schůzkách jsem odpověď nenašel.", excerpts: 3) == "Ve schůzkách jsem odpověď nenašel.",
              "question answer: 'nothing found' alone stays")
        check(AppModel.cleanedLibraryAnswer("Běží [2, 5] a [1–2], viz [7; 9].", excerpts: 5) == "Běží [2][5] a [1][2], viz .",
              "question answer: grouped citations become one per number, numbers not sent go")
        let bang = MeetingsView.linkedAnswer("Zapnuté![3]", sources: 3)
        check(bang.runs.contains { $0.link?.absoluteString == "dictum-zdroj://3" }, "question answer: a citation after '!' is a link")
        var pairQuery = MeetingSearch.Query("media streaming")
        pairQuery.weigh([MeetingSearch.wordStarts("media streaming"), MeetingSearch.wordStarts("social media"), MeetingSearch.wordStarts("x")])
        check(pairQuery.matches("Media streaming package běží.") && !pairQuery.matches("Social media plán."),
              "question weights: two words both needed in the line")
        var numberQuery = MeetingSearch.Query("rozpočet 21")
        numberQuery.weigh((0..<10).map { i in MeetingSearch.cachedStarts(url: nil, text: "**Jan** _00:21_: Text \(i).\n**Eva** _01:\(10 + i)_: Další.") }
            + [MeetingSearch.cachedStarts(url: nil, text: "**Jan** _00:05_: Rozpočet 21 milionů.")])
        check((numberQuery.weights["21"] ?? 0) > 1 && !numberQuery.matches("Rozpočet 210 milionů.") && numberQuery.matches("Rozpočet 21 milionů."),
              "question weights: line times do not count, a number matches only as a whole")
        var typoQuery = MeetingSearch.Query("media streemink package")
        typoQuery.weigh([MeetingSearch.wordStarts("media streaming package"), MeetingSearch.wordStarts("jiné")])
        check(typoQuery.matches("Media streaming package běží."), "question weights: a word no meeting has does not block the others")
        let linked = MeetingsView.linkedAnswer("Běží [2], viz [9].", sources: 3)
        check(linked.runs.contains { $0.link?.absoluteString == "dictum-zdroj://2" } && String(linked.characters).contains("[9]")
              && !linked.runs.contains { $0.link?.absoluteString == "dictum-zdroj://9" },
              "question answer: [n] of a source is a link, a number without a source stays text")

        // Sharing the whole transcript: plain text, "Já" as the owner's name, no Markdown, a safe file name.
        let shareMd = "# Schůzka · 1. 1. 2026 9:00\n\n**Já** _00:01_: Začneme rozpočtem.\n\n**Eva Tichá** _00:07_: Dobře, mám čísla.\n\n**Já** _01:02_: Díky."
        let shared = MeetingShare.plainText(title: "Rozpočet", date: Date(timeIntervalSince1970: 0), markdown: shareMd, owner: "Karel Dvořák")
        let sharedLines = shared.components(separatedBy: "\n")
        check(sharedLines.first == "Rozpočet" && shared.contains("Karel Dvořák, Eva Tichá")
              && shared.contains("Karel Dvořák (00:01): Začneme rozpočtem.") && shared.contains("Eva Tichá (00:07): Dobře, mám čísla.")
              && !shared.contains("**") && !shared.contains("_00") && !shared.contains("Já ") && !shared.contains("# "),
              "share transcript: plain text, speakers in order, the owner's name for Já")
        check(MeetingShare.plainText(title: "X", date: Date(), markdown: "# Schůzka\n\nPoznámka", owner: "A").isEmpty,
              "share transcript: nothing to share without transcript lines")
        check(MeetingShare.plainText(title: "X", date: Date(), markdown: shareMd, owner: " ").contains("Já (00:01)"),
              "share transcript: Já stays when the owner has no name")
        let shareName = MeetingShare.fileName(title: "Q1/Q2: plán")
        check(!shareName.contains("/") && !shareName.contains(":") && shareName.hasSuffix(".txt") && shareName.hasPrefix("Q1-Q2- plán"),
              "share transcript: file name without / and :")
        check(!MeetingShare.fileName(title: "..tajné? \"x\"").hasPrefix(".") && !MeetingShare.fileName(title: "a?b").contains("?")
              && MeetingShare.fileName(title: String(repeating: "字", count: 120)).utf8.count <= 255,
              "share transcript: no hidden file, no forbidden characters, fits a file name")
        check(MeetingShare.plainText(title: "X", date: Date(), markdown: shareMd, owner: "A", draft: true).contains("\n")
              && MeetingShare.plainText(title: "X", date: Date(), markdown: shareMd, owner: "A", draft: true)
                .components(separatedBy: "\n").count == sharedLines.count + 1,
              "share transcript: a draft says so under the heading")
        if let file = try? MeetingShare.writeFile(text: shared, title: "Rozpočet") {
            check((try? String(contentsOf: file, encoding: .utf8)) == shared && file.path.hasPrefix(MeetingShare.folder.path),
                  "share transcript: the file holds the text, in the share folder")
            try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
        } else {
            check(false, "share transcript: the file is written")
        }

        check(SummaryCards.readingMinutes(String(repeating: "slovo ", count: 450)) == 3 && SummaryCards.readingMinutes("") == 1,
              "summary reading time: 200 words a minute, at least 1")
        check(AppModel.isRuleTitle("Thank · Psala · Samozřejmě") && !AppModel.isRuleTitle("Marketing sync"),
              "names made by the rules are recognised")
        check(AppModel.isRuleSummary("## Shrnutí\n_Souhrn podle pravidel. Apple Intelligence není zapnutý._") && !AppModel.isRuleSummary("Krátké shrnutí."),
              "summaries made by the rules are recognised")
        check(ClaudeCLI.isLoginError("Not logged in · Please run /login") && !ClaudeCLI.isLoginError("Rate limit reached"),
              "Claude Code without login is told apart from other errors")
    }

    /// The open launcher pill stays open while the pointer is on it or next to it, the screen edge included.
    static func launcherZone() {
        // Panel flush with the right edge of a 1512 pt wide screen, size "Střední" (0.86).
        let scale: CGFloat = 0.86
        let panel = NSRect(x: 1512 - 300 * scale, y: 300, width: 300 * scale, height: 244 * scale)
        let zone = LauncherState.keepOpenZone(panel: panel, scale: scale)
        check(zone.contains(NSPoint(x: 1511.5, y: panel.midY)), "launcher: pointer at the screen edge beside the pill keeps it open")
        check(zone.contains(NSPoint(x: 1511.5, y: panel.midY + 182 * scale / 2 + 10)), "launcher: pointer just above the pill at the edge keeps it open")
        let pillLeft = panel.maxX - (66 + LauncherState.pillInset) * scale
        check(zone.contains(NSPoint(x: pillLeft - 10, y: panel.midY)), "launcher: pointer just left of the pill keeps it open")
        check(!zone.contains(NSPoint(x: pillLeft - 60, y: panel.midY)), "launcher: pointer well left of the pill closes it")
        check(!zone.contains(NSPoint(x: 1511.5, y: panel.midY + 182 * scale / 2 + 60)), "launcher: pointer far above the pill closes it")
        // Opening: within 48 pt of the closed handle (handle size 90 %).
        let open = LauncherState.openZone(panel: panel, scale: scale, handleScale: 0.9)
        let handleLeft = panel.maxX - (LauncherState.handleSize.width * 0.9 + LauncherState.handleInset) * scale
        check(open.contains(NSPoint(x: handleLeft - 45, y: panel.midY)), "launcher: pointer 45 pt left of the handle opens it")
        check(open.contains(NSPoint(x: 1511.5, y: panel.midY + LauncherState.handleSize.height * 0.9 * scale / 2 + 45)), "launcher: pointer 45 pt above the handle at the edge opens it")
        check(!open.contains(NSPoint(x: handleLeft - 55, y: panel.midY)), "launcher: pointer 55 pt left of the handle does not open it")
        let onScreen = open.intersection(NSRect(x: 0, y: 0, width: 1512, height: 982))
        check(zone.contains(onScreen), "launcher: the open zone lies inside the keep-open zone, so the pill never closes under the pointer")
    }

    static func objcExceptions() {
        let plain = DictumCatchException {
            NSException(name: .genericException, reason: "test", userInfo: nil).raise()
        }
        check(plain?.reason == "test", "Objective-C exception is caught and returned")
        check(DictumCatchException {} == nil, "no exception gives nil")
        // A real AVAudioEngine exception, without a microphone: a second tap on the same bus.
        let engine = AVAudioEngine()
        let mixer = engine.mainMixerNode
        let format = mixer.outputFormat(forBus: 0)
        let first = DictumCatchException { mixer.installTap(onBus: 0, bufferSize: 1024, format: format) { _, _ in } }
        let second = DictumCatchException { mixer.installTap(onBus: 0, bufferSize: 1024, format: format) { _, _ in } }
        check(first == nil && second != nil, "second installTap throws and is caught (\(second?.reason ?? "-"))")
        let again = DictumCatchException {
            mixer.removeTap(onBus: 0)
            mixer.installTap(onBus: 0, bufferSize: 1024, format: format) { _, _ in }
        }
        check(again == nil, "removeTap before installTap avoids the exception")
        mixer.removeTap(onBus: 0)
    }

    static func shortcutChange() {
        let leftShift = DictationKey(keyCode: 56, modifiers: 0, keyName: nil)
        let rightOption = DictationKey(keyCode: 61, modifiers: 0, keyName: nil)
        let optionSpace = DictationKey(keyCode: 49, modifiers: NSEvent.ModifierFlags.option.rawValue, keyName: "Space")
        let start = [ShortcutBinding(action: .pushToTalk, key: leftShift),
                     ShortcutBinding(action: .pushToTalk, key: optionSpace),
                     ShortcutBinding(action: .handsFree, key: rightOption, doubleTap: true)]
        let changed = ShortcutStore.adding(rightOption, for: .pushToTalk, to: start)
        let dictation = changed.filter { $0.action == .pushToTalk }
        check(dictation.count == 1 && dictation.first?.key == rightOption, "new dictation key replaces all old ones")
        check(dictation.first?.doubleTap == false, "dictation key is hold, not double tap")
        check(changed.contains { $0.action == .handsFree }, "hands-free key survives a dictation change")
        let added = ShortcutStore.adding(leftShift, for: .handsFree, to: start)
        check(added.filter { $0.action == .handsFree }.count == 2, "hands-free keys are added, not replaced")
        check(added.last?.doubleTap == true, "lone modifier for hands-free is a double tap")
        modifierChords()
    }

    /// Modifier keys pressed together are recorded as one chord; a single modifier stays a single key.
    static func modifierChords() {
        var tracker = ModifierChordTracker()
        // Left ⌃ down, left ⌥ down, ⌃ up, ⌥ up: chord ⌃⌥.
        _ = tracker.event(keyCode: 59, down: true)
        _ = tracker.event(keyCode: 58, down: true)
        check(tracker.event(keyCode: 59, down: false) == nil, "chord is not recorded while a key is still held")
        let chord = tracker.event(keyCode: 58, down: false)
        check(chord?.isChord == true && chord?.label == "⌃⌥", "⌃ with ⌥ is recorded as chord ⌃⌥")
        // fn with ⌃.
        _ = tracker.event(keyCode: 63, down: true)
        _ = tracker.event(keyCode: 59, down: true)
        _ = tracker.event(keyCode: 59, down: false)
        let fnChord = tracker.event(keyCode: 63, down: false)
        check(fnChord?.label == "fn⌃", "fn with ⌃ is recorded as chord fn⌃")
        // A single key alone.
        _ = tracker.event(keyCode: 61, down: true)
        let single = tracker.event(keyCode: 61, down: false)
        check(single?.isChord == false && single?.keyCode == 61, "right ⌥ alone stays a single key")
        // Held check at run time.
        if let chord {
            check(chord.modifiersHeld(in: [.control, .option]), "chord ⌃⌥ is held when both are down")
            check(!chord.modifiersHeld(in: [.option]), "chord ⌃⌥ is not held with ⌥ only")
            check(ShortcutStore.adding(chord, for: .handsFree, to: []).first?.doubleTap == false, "chord needs no double tap")
        }
        let shift = DictationKey(keyCode: 56, modifiers: 0, keyName: nil)
        check(shift.label == "⇧" && !shift.isChord, "old single-key bindings keep their label")
    }

    /// A recording never ends because the call window is hidden for a while (switching windows).
    static func autoStopRules() {
        check(!AppModel.shouldAutoStop(absent: 60, quiet: 900), "a short window switch does not stop an automatic recording")
        check(!AppModel.shouldAutoStop(absent: 900, quiet: 60), "a window gone for 15 min does not stop it while people talk")
        check(!AppModel.shouldAutoStop(absent: 3 * 60, quiet: 3 * 60), "the old 3 min rule no longer stops it")
        check(AppModel.shouldAutoStop(absent: 15 * 60, quiet: 10 * 60), "a call gone 15 min with 10 min silence stops the recording")

        // Fast end of a Teams call: no call window and Teams no longer capturing from the microphone.
        func verdict(_ signal: AppModel.EndSignal, endFor: TimeInterval = 0, checks: Int = 0, armed: Bool = true,
                     keep: Bool = false, absent: TimeInterval = 0, quiet: TimeInterval = 0,
                     quit: TimeInterval = 0) -> AppModel.AutoStopVerdict {
            AppModel.autoStopVerdict(signal: signal, endFor: endFor, endChecks: checks, armed: armed,
                                     keepAfterCall: keep, absent: absent, quiet: quiet, quitFor: quit)
        }
        check(verdict(.teamsEnded, endFor: 65, checks: 13, absent: 65) == .stop(.teamsEnded),
              "a Teams call gone with the microphone off for 65 s stops the recording, even while someone talks")
        check(verdict(.teamsEnded, endFor: 5, checks: 1, absent: 5) == .keep,
              "a 5 s Teams window reload with the microphone off does not stop it (2026-11-26 17:12)")
        check(verdict(.teamsEnded, endFor: 15, checks: 4, absent: 15) == .stop(.teamsEnded),
              "the end holds 15 s over four checks: the recording stops (was 60 s, 2026-12-03)")
        check(verdict(.teamsEnded, endFor: 10, checks: 3, absent: 10) != .stop(.teamsEnded),
              "10 s is below the end confirmation")
        check(verdict(.teamsEnded, endFor: 14.9, checks: 4, absent: 15) == .stop(.teamsEnded),
              "timer drift: the 4th check at 14.9 s stops instead of showing 1 s")
        check(verdict(.teamsEnded, endFor: 70, checks: 2, absent: 70) != .stop(.teamsEnded),
              "few checks after a main-thread stall or sleep do not stop it")
        check(verdict(.teamsEnded, endFor: 10, checks: 3, absent: 10) == .warn(remaining: 5),
              "from 8 s a toast counts down the stop")
        check(verdict(.teamsEnded, endFor: 600, checks: 120, armed: false, absent: 600) == .keep,
              "a call window seen under 30 s (Teams splash) does not arm the fast rule")
        check(verdict(.teamsEnded, endFor: 600, checks: 120, keep: true, absent: 600) == .keep,
              "Keep recording keeps it after the call")
        check(verdict(.teamsEnded, endFor: 3600, checks: 720, keep: true, absent: 3600, quiet: 900) == .stop(.fallback),
              "after Keep recording the slow rule still ends a forgotten recording")
        check(verdict(.unknown, absent: 600) == .keep,
              "window gone but the microphone on or unknown (muted listener) never stops it fast")
        check(verdict(.teamsQuit, absent: 600, quit: 35) == .keep, "Teams relaunching for 35 s does not stop it")
        check(verdict(.teamsQuit, absent: 181, quit: 181) == .stop(.teamsQuit), "Teams quit for 3 min after a Teams call stops it")
        check(verdict(.teamsQuit, absent: 900, quit: 20) == .keep,
              "the Teams-quit wait counts from the quit, not from when the window went")
        check(verdict(.teamsQuit, armed: false, absent: 181, quit: 181) == .keep, "Teams quit after a splash window keeps the slow rule")
        check(verdict(.teamsEnded, endFor: 70, checks: 1, absent: 70) == .warn(remaining: 10),
              "after sleep the countdown shows the checks still missing, not 1 s")
        check(verdict(.unknown, absent: 15 * 60, quiet: 10 * 60) == .stop(.fallback),
              "Zoom, Webex and Meet keep the 15 + 10 min rule")
        check(verdict(.present, endFor: 999, checks: 99, absent: 999, quiet: 999) == .keep, "a visible call never stops")
    }

    static func deadlines() {
        let done = DispatchSemaphore(value: 0)
        var fast: Int?
        var slow: Int?
        var slowElapsed: Double = 0
        Task.detached {
            fast = await Notetaker.withDeadline(2, "test rychlé") { 7 }
            let began = Date()
            slow = await Notetaker.withDeadline(0.3, "test pomalé") { () async -> Int? in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                return 9
            }
            slowElapsed = Date().timeIntervalSince(began)
            done.signal()
        }
        _ = done.wait(timeout: .now() + 10)
        check(fast == 7, "a quick model call returns its result (got \(String(describing: fast)), slow \(String(describing: slow)), \(slowElapsed) s)")
        check(slow == nil && slowElapsed < 2, "a stuck model call is given up after its deadline (\(String(format: "%.2f", slowElapsed)) s)")
    }

    static func shortcuts() {
        var taps = TapDetector()
        let id = UUID()
        check(!taps.isDouble(id, now: 100), "a single tap does not fire a double-tap shortcut")
        check(taps.isDouble(id, now: 100.2), "two quick taps fire it")
        check(!taps.isDouble(id, now: 100.3), "after a pair the next tap starts a new pair")
        check(!taps.isDouble(id, now: 105), "two taps far apart do not fire it")
        let other = UUID()
        _ = taps.isDouble(other, now: 200)
        check(!taps.isDouble(id, now: 200.1), "taps of one shortcut do not count for another")
        let noon = Date(timeIntervalSince1970: 1_796_400_000)
        check(AppModel.mayResumeRecording(meetingDate: noon.addingTimeInterval(-3600), now: noon, hasAudio: true, busy: false),
              "resume: a meeting from earlier today with audio can be resumed")
        check(!AppModel.mayResumeRecording(meetingDate: noon.addingTimeInterval(-3 * 86_400), now: noon, hasAudio: true, busy: false),
              "resume: an older meeting is not offered")
        check(!AppModel.mayResumeRecording(meetingDate: noon.addingTimeInterval(-60), now: noon, hasAudio: false, busy: false),
              "resume: a meeting without audio is not offered")
        check(!AppModel.mayResumeRecording(meetingDate: noon.addingTimeInterval(-60), now: noon, hasAudio: true, busy: true),
              "resume: nothing is offered while recording or finishing")
        let rightOption = DictationKey(keyCode: 61, modifiers: 0, keyName: nil)
        let optionSpace = DictationKey(keyCode: 49, modifiers: NSEvent.ModifierFlags.option.rawValue, keyName: "Space")
        let rightShift = DictationKey(keyCode: 60, modifiers: 0, keyName: nil)
        check(AppModel.handsFreeTakesOver(isDictating: true, handsFree: false, heldKeyCode: 61, handsFreeKey: rightOption),
              "a double tap on the held hold-to-talk modifier keeps its dictation, hands-free")
        check(AppModel.handsFreeTakesOver(isDictating: true, handsFree: false, heldKeyCode: 61, handsFreeKey: optionSpace),
              "a hands-free combination on the held modifier keeps the dictation")
        check(!AppModel.handsFreeTakesOver(isDictating: true, handsFree: false, heldKeyCode: 61, handsFreeKey: rightShift),
              "hands-free on another key stops a hold-to-talk dictation")
        check(!AppModel.handsFreeTakesOver(isDictating: true, handsFree: true, heldKeyCode: nil, handsFreeKey: rightOption),
              "a double tap during hands-free dictation stops it")
        check(!AppModel.handsFreeTakesOver(isDictating: false, handsFree: false, heldKeyCode: nil, handsFreeKey: rightOption),
              "a double tap with no dictation starts one")

        let legacy = ShortcutStore.legacyBindings(trigger: "rightShift")
        check(legacy.contains { $0.action == .pushToTalk && $0.key.isModifierOnly && $0.key.keyCode == 60 },
              "old default key (right Shift) becomes a hold-to-talk binding")
        check(legacy.contains { $0.action == .pushToTalk && !$0.key.isModifierOnly && $0.key.keyName == "Space" },
              "option + space stays as a hold-to-talk binding")
        check(ShortcutAction.allCases.count == 3, "three shortcut actions")
        let round = try? JSONDecoder().decode([ShortcutBinding].self, from: JSONEncoder().encode(legacy))
        check(round == legacy, "bindings survive a save and load")
    }

    static func liveVoices() {
        func voice(_ seed: Float) -> [Float] { (0..<64).map { sin(Float($0) * seed) } }
        let a = voice(0.3), b = voice(1.7)
        let live = LiveVoices()
        let first = live.label(for: a, prefix: "Host", first: nil, named: [])
        let second = live.label(for: b, prefix: "Host", first: nil, named: [])
        let again = live.label(for: a, prefix: "Host", first: nil, named: [])
        check(first == "Host 1" && second == "Host 2" && again == "Host 1", "a returning voice keeps its label, a new voice gets a new one")
        let named = live.label(for: voice(4.1), prefix: "Host", first: "Petr", named: [])
        check(named == "Petr", "the first unnamed voice takes the participant's name")
        check(live.label(for: voice(5.5), prefix: "Host", first: "Petr", named: []) == "Host 3", "a second unnamed voice gets a number")

        // Two stretches of speech separated by a pause of 0.5 s are two units; a 0.2 s pause is not a break.
        var samples = [Float](repeating: 0, count: 16_000 * 4)
        for i in 0..<16_000 { samples[i] = 0.2 * sin(Float(i) * 0.3) }
        for i in 24_000..<40_000 { samples[i] = 0.2 * sin(Float(i) * 0.3) }
        check(Notetaker.speechUnits(samples, minRMS: 0.005).count == 2, "a pause of half a second splits two speakers")
        var short = samples
        for i in 16_000..<19_200 { short[i] = 0 }
        for i in 19_200..<24_000 { short[i] = 0 }
        check(Notetaker.speechUnits(short, minRMS: 0.005).count == 2 || Notetaker.speechUnits(short, minRMS: 0.005).count == 1,
              "a short pause does not invent a third stretch")
    }

    static func noiseInsideLines() {
        check(RuleSummarizer.denoise("Žičan, čNK, ČNKO, ČNKO, ČNKO, Google, Google, Google, No, určitě, no") == "Žičan, Google, No, určitě, no",
              "junk tokens and repeated words go, speech stays")
        check(RuleSummarizer.denoise("Čau, ČNKO, ČNKO") == "Čau,", "Czech greeting stays, junk goes")
        check(RuleSummarizer.denoise("ČNKO, ČK, ČR") .isEmpty, "a line of junk only becomes empty")
        check(AppModel.headingParts("# Plán · 16. 11. 2026 15:36")?.name == "Plán", "heading parts still parse")
        check(TeamsParticipants.personName(from: "Wednesday Nov") == nil, "a weekday and a month are not a participant")
        check(TeamsParticipants.personName(from: "Novák, Jiří") == "Jiří Novák", "a real name still passes")
    }

    static func mcpConnector() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-selftest-mcp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try? FileManager.default.createDirectory(at: folder.appendingPathComponent("Eshop"), withIntermediateDirectories: true)
        try? "# Kampaň eshop · 18. 11. 2026 9:00\n\n**Já** _00:01_: Spustíme kampaň v pondělí.\n\n**Petr** _00:05_: Souhlasím.\n"
            .write(to: folder.appendingPathComponent("Eshop/schuzka-2026-11-18_09-00 Kampaň.md"), atomically: true, encoding: .utf8)
        try? "# Porada · 17. 11. 2026 10:00\n\n**Já** _00:01_: Ahoj.\n"
            .write(to: folder.appendingPathComponent("schuzka-2026-11-17_10-00.md"), atomically: true, encoding: .utf8)

        let initReply = MCPConnector.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize",
                                             "params": ["protocolVersion": "2025-06-18"]], folder: folder)
        let initResult = initReply?["result"] as? [String: Any]
        check((initResult?["serverInfo"] as? [String: Any])?["name"] as? String == "dictum", "connector answers initialize")
        check(MCPConnector.handle(["jsonrpc": "2.0", "method": "notifications/initialized"], folder: folder) == nil,
              "connector does not answer notifications")
        let tools = ((MCPConnector.handle(["jsonrpc": "2.0", "id": 2, "method": "tools/list"], folder: folder)?["result"]
                      as? [String: Any])?["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
        check(tools.contains("list_meetings") && tools.contains("save_summary"), "connector lists its tools")

        let list = MCPConnector.call("list_meetings", [:], folder: folder)
        check(list.text.contains("Eshop/schuzka-2026-11-18_09-00 Kampaň") && list.text.contains("Kampaň eshop")
              && list.text.hasPrefix("- id: Eshop/"), "meetings listed newest first with folder ids")
        let one = MCPConnector.call("get_meeting", ["id": "Eshop/schuzka-2026-11-18_09-00 Kampaň"], folder: folder)
        check(!one.isError && one.text.contains("Spustíme kampaň"), "connector reads a meeting")
        check(MCPConnector.call("get_meeting", ["id": "../../etc/passwd"], folder: folder).isError, "connector refuses paths outside the folder")
        let found = MCPConnector.call("search_transcripts", ["query": "souhlasim"], folder: folder)
        check(found.text.contains("Souhlasím"), "search ignores diacritics")
        let ranked = MCPConnector.call("search_transcripts", ["query": "kampaně spustit"], folder: folder)
        check(ranked.text.contains("Spustíme kampaň"), "search matches Czech word forms by their start (\(ranked.text.prefix(120)))")

        // Search across meetings, pure part.
        let day = MeetingSearch.date(fromFileName: "schuzka-2026-11-26_17-12 X.md")
        let other = MeetingSearch.date(fromFileName: "schuzka-2026-11-20_09-00.md")
        let sources = [
            MeetingSearch.Source(id: "a", url: URL(fileURLWithPath: "/a.md"), title: "SFMC", date: day, transcript: """
            # SFMC

            **Roman Bílý** _18:13_: A ještě jeden path optimizer si dáš do té druhé větve.

            **Simona Horáková** _18:26_: Black Friday kampaň spustíme v pondělí.

            **Já** _18:30_: Dobře, pošlu to Simono.
            """, summary: "## Další kroky\n- Spustit kampaň na Black Friday v pondělí – Simona"),
            MeetingSearch.Source(id: "b", url: URL(fileURLWithPath: "/b.md"), title: "CRM", date: other, transcript: """
            # CRM

            **Host 1** _01:00_: Kampaně běží, Black Friday ještě ne.

            **Host 2** _01:10_: Fridge is empty.
            """, summary: ""),
        ]
        let bf = MeetingSearch.search("black friday kampaně", in: sources)
        check(bf.first?.speaker == "Simona Horáková" && bf.contains { $0.isSummary } && bf.contains { $0.id == "b" },
              "search: the line with the query's words in its order first, then the summary point and other meetings")
        check(!bf.contains { $0.text.hasPrefix("Fridge") }, "search: a word start must open a word ('fri' in Fridge is not Friday)")
        check(MeetingSearch.search("path optimizer", in: sources).first?.before == nil
              && MeetingSearch.search("path optimizer", in: sources).first?.after?.hasPrefix("Simona Horáková:") == true,
              "search: a hit carries its neighbouring line")
        check(MeetingSearch.search("kampaň", in: sources, speaker: "simona").allSatisfy { $0.speaker == "Simona Horáková" },
              "search: speaker filter")
        check(MeetingSearch.search("kampaň", in: sources, from: MeetingSearch.day("2026-11-25")).allSatisfy { $0.id == "a" },
              "search: date filter")
        check(MeetingSearch.search("co jsme", in: sources).isEmpty, "search: stop words alone find nothing")
        check(["Built-in Retina Display", "PowerPoint Live", "Browse OneDrive", "On Hold"].allSatisfy(SpeakerNaming.isGeneric),
              "screen-sharing picker entries are no participants")
        let saved = MCPConnector.call("save_summary", ["id": "schuzka-2026-11-17_10-00", "summary": "## Shrnutí\n- pozdrav"], folder: folder)
        let summary = try? String(contentsOf: folder.appendingPathComponent("schuzka-2026-11-17_10-00.summary.txt"), encoding: .utf8)
        check(!saved.isError && summary?.contains("pozdrav") == true, "connector saves a summary next to the meeting")
    }

    static func speakerNaming() {
        check(SpeakerNaming.introducedName(in: "Ahoj, jmenuju se Petr a jsem z eshopu.", strongOnly: true) == "Petr",
              "introduction gives the name")
        check(SpeakerNaming.introducedName(in: "tady je to dobré", strongOnly: false) == nil,
              "a lower-case word after 'tady je' is not a name")
        let people = ["Petr Novák", "Jana Malá", "Jiří Novák"]
        let lines: [(speaker: String, text: String)] = [
            ("Já", "Ahoj všem."),
            ("Host 1", "Čau, tady Petr, slyšíte mě?"),
            ("Osoba 2", "Jo, slyšíme."),
        ]
        let named = SpeakerNaming.suggestions(lines: lines, participants: people, owner: "Jiří Novák")
        check(named["Host 1"] == "Petr Novák", "introduction matched to the Teams participant's full name")
        check(named["Osoba 2"] == "Jana Malá", "last voice gets the last participant, never the owner")
        let unknown = SpeakerNaming.suggestions(lines: [("Osoba 1", "Tady Karel.")], participants: [], owner: "")
        check(unknown.isEmpty, "without participants only a strong introduction counts")
        let two = SpeakerNaming.suggestions(lines: [("Osoba 1", "Jo."), ("Osoba 2", "Ne.")], participants: ["A B", "C D"])
        check(two.isEmpty, "two open voices and two people: no guess")
        let team = ["Josef Kolář", "Simona Horáková", "Roman Bílý", "Jiří Novák"]
        let addressed = SpeakerNaming.suggestions(lines: [
            ("Host 2", "Maybe Pepo, you can paste it in the chat."),
            ("Host 1", "I'm pasting it in the chat."),
            ("Host 2", "Last week we sat down with Roman and checked it."),
            ("Osoba 1", "Okay."),
            ("Petr Holub", "Thank you, Pepo."),
            ("Host 1", "You're welcome."),
        ], participants: team, owner: "Jiří Novák")
        check(addressed["Host 1"] == "Josef Kolář", "the voice answering 'Pepo' is suggested as Josef")
        check(addressed["Osoba 1"] == nil, "a mention ('with Roman') is no address")
        check(SpeakerNaming.isAddressed(any: SpeakerNaming.addressForms(of: "Simona Horáková"), in: "Díky, Simono."),
              "Czech vocative of a first name is an address")
        check(!SpeakerNaming.isAddressed(any: SpeakerNaming.addressForms(of: "Petr Holub"), in: "Petr said it works."),
              "a name in a sentence is no address")
    }

    static func transcriptSearch() {
        let entries = [
            AppModel.TranscriptEntry(speaker: "Já", time: "00:01", text: "Ahoj, jak se máš", index: 0),
            AppModel.TranscriptEntry(speaker: "Osoba 1", time: "00:05", text: "Dobře, díky", index: 1)
        ]
        check(TranscriptSearch.filter(entries, query: "mas").count == 1, "transcript search ignores diacritics")
        check(TranscriptSearch.filter(entries, query: "osoba").count == 1, "transcript search also matches the speaker")
        check(TranscriptSearch.filter(entries, query: "").count == 2, "an empty transcript query keeps every line")
        check(TranscriptSearch.filter(entries, query: "neexistuje").isEmpty, "a missing word gives no lines")
    }

    static func teamsSpeakers() {
        check(TeamsParticipants.personName(from: "Novak, Jiri (ACME)") == "Jiri Novak", "a Teams tile 'Surname, Firstname (org)' gives the person's name")
        check(TeamsParticipants.personName(from: "Dvorak, Tomas 3 (Example s.r.o.)") == "Tomas Dvorak", "a Teams number after the name is dropped")
        check(TeamsParticipants.personName(from: "Svoboda, Karel (Sample Engineering s.r.o.)") == "Karel Svoboda", "a long organisation in brackets is dropped")
        check(TeamsParticipants.personName(from: "Jiří Novák, video is on") == "Jiří Novák", "a status after the name is still dropped")
        check(TeamsSpeakers.isMarker("Novak, Jiri, speaking") && !TeamsSpeakers.isMarker("Novak, Jiri, muted"), "the speaking marker is recognised, muted is not")
        let loop = "ČNKO, ČNKO, ČNKO, ČNKO, ČNKO, ČNKO, ČNKO, ČNKO"
        check(RuleSummarizer.isLooping(loop), "a repeated word loop is recognised")
        check(!RuleSummarizer.isLooping("Dneska budeme řešit eshop a newsletter, eshop je priorita."), "a normal sentence is not a loop")
        let md = "**Osoba 1** _00:10_: \(loop)\n**Já** _00:12_: Souhlasím s tím.\n**Ostatní** _00:20_: Dneska budeme řešit eshop a newsletter.\n"
        check(RuleSummarizer.usableLines(md).count == 2, "loop lines are left out of the usable transcript")
        // Attribution: remote lines take the one person speaking at their time, the mic line keeps "Já".
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-speak-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let transcript = folder.appendingPathComponent("schuzka-t.md")
        try? "# Porada · 18. 11. 2026 9:00\n\n**Host 1** _00:10_: Ahoj, tady Ales.\n\n**Já** _00:11_: Čau.\n\n**Host 2** _00:40_: A já zase.\n\n".write(to: transcript, atomically: true, encoding: .utf8)
        let timeline = SpeakingWatch.File(start: Date(timeIntervalSince1970: 0), samples: [
            SpeakingWatch.Sample(t: 10, names: ["Tomas Dvorak"]),
            SpeakingWatch.Sample(t: 40, names: ["Petr Sokol", "Tomas Dvorak"])
        ])
        if let data = try? JSONEncoder().encode(timeline) {
            try? data.write(to: SpeakingWatch.fileURL(for: transcript))
        }
        let renamed = SpeakerAttribution.apply(transcript: transcript, owner: nil)
        let after = (try? String(contentsOf: transcript, encoding: .utf8)) ?? ""
        check(renamed == 1 && after.contains("**Tomas Dvorak** _00:10_: Ahoj"), "a remote line takes the only speaker at its time")
        check(after.contains("**Já** _00:11_: Čau.") && after.contains("**Host 2** _00:40_: A já zase."), "two speakers at once and the mic line keep their labels")
    }

    /// Teams compact view, 2026-11-23: one parsed tile, a toolbar button with "active speaker" in it, and a first name "Jan".
    static func teamsSpeakerFixes() {
        // Names in the tile labels of the compact call window, verbatim from the diagnostics log.
        check(TeamsParticipants.personName(from: "Šebek, Jan (ACME) Guest, Has control of production tools, Context menu is available") == "Jan Šebek",
              "a first name Jan is a person, not the month")
        check(TeamsParticipants.personName(from: "Jan Šebek, Has control of production tools, Context menu is available") == "Jan Šebek",
              "a tile 'Firstname Surname, statuses' gives the name")
        check(TeamsParticipants.personName(from: "Kolarova, Jitka (EXT), Has control of production tools, Context menu is availab") == "Jitka Kolarova",
              "a tile 'Surname, Firstname (org), statuses' gives the name")
        check(TeamsParticipants.personName(from: "Novak, Jiri, Speaking") == "Jiri Novak", "a tile 'Surname, Firstname, Speaking' gives the name")
        check(TeamsParticipants.personName(from: "Myself video, Novak, Jiri (ACME), Has control of production tools, Unmuted") == nil,
              "the user's own video tile is not a participant")
        check(TeamsParticipants.personName(from: "Wednesday Nov") == nil && TeamsParticipants.personName(from: "Nov 18") == nil,
              "calendar text is still not a participant")
        check(!TeamsParticipants.looksLikeDate("Jan Šebek") && !TeamsParticipants.looksLikeDate("May Lee"), "a month abbreviation alone is a first name")
        check(TeamsParticipants.looksLikeDate("Wednesday 18 Nov 10:30") && TeamsParticipants.looksLikeDate("Pondělí 18")
              && TeamsParticipants.looksLikeDate("18 Jan"), "a weekday, or a month next to a number, is a date")
        check(!SpeakerUnify.isDateLabel("Jan Šebek") && SpeakerUnify.isDateLabel("Wednesday Nov") && !SpeakerUnify.isDateLabel("Host 1"),
              "the cleanup keeps Jan Šebek and still drops calendar labels")

        // Speaking marker: a whole status, never a button label.
        check(!TeamsSpeakers.isMarker("Show only active speaker"), "the compact view button is not a speaking marker")
        check(TeamsSpeakers.isMarker("Šebek, Jan (ACME), Speaking"), "a speaking status in a tile label is a marker")

        typealias Node = TeamsSpeakers.Node
        func tile(_ label: String, _ children: [Node] = []) -> Node { Node(role: "AXMenuItem", texts: [label, label], children: children) }
        let toolbar = Node(role: "AXGroup", texts: [], children: [
            Node(role: "AXToolbar", texts: []),
            Node(role: "AXButton", texts: ["Minimise", "Minimise"]),
            Node(role: "AXButton", texts: ["Show only active speaker", "Show only active speaker"]),
            Node(role: "AXButton", texts: ["Maximise meeting window", "Maximise meeting window"])
        ])
        let gallery = Node(role: "AXGroup", texts: [], children: [
            tile("Myself video, Novak, Jiri (ACME), Has control of production tools, Unmuted, Has context menu"),
            tile("Kolarova, Jitka (EXT), Has control of production tools, Context menu is available"),
            tile("Šebek, Jan (ACME) Guest, Has control of production tools, Context menu is available")
        ])
        let window = Node(role: "AXWindow", texts: ["Meeting compact view | Marketing sync | Acme Group | a@b.cz"], children: [
            Node(role: "AXWebArea", texts: ["Meeting compact view | Marketing sync | Acme Group | a@b.cz"], children: [toolbar, gallery])
        ])
        let compact = TeamsSpeakers.tiles(in: window)
        check(compact.map(\.name) == ["Jitka Kolarova", "Jan Šebek"], "the compact view gives both remote tiles")
        check(compact.allSatisfy { !$0.speaking }, "nobody speaks in the compact view without a speaking status in a tile")

        let talking = Node(role: "AXWindow", texts: ["Meeting | Porada"], children: [
            toolbar,
            tile("Kolarova, Jitka (EXT), Context menu is available"),
            tile("Šebek, Jan (ACME), Context menu is available", [Node(role: "AXStaticText", texts: ["Speaking"])]),
            tile("Sokol, Petr, Speaking")
        ])
        let speaking = TeamsSpeakers.tiles(in: talking).filter(\.speaking).map(\.name)
        check(speaking == ["Jan Šebek", "Petr Sokol"], "a status in a tile or inside it marks that tile only")
        let nested = Node(role: "AXGroup", texts: [], children: [
            tile("Kolarova, Jitka (EXT)"),
            Node(role: "AXGroup", texts: [], children: [Node(role: "AXStaticText", texts: ["Speaking"])])
        ])
        check(TeamsSpeakers.tiles(in: nested).allSatisfy { !$0.speaking }, "a status outside every tile marks nobody")

        // Refine, 2026-11-23: two remote voices, S2 recognised as Jan Šebek. Only the last unknown voice takes the last free name.
        let voices: [String: Double] = ["S1": 106.9, "S2": 105.2]
        let one = Notetaker.soleRemote(voices, known: ["S2": "Jan Šebek"], participants: ["Jitka Kolarova"])
        check(one?.cluster == "S1" && one?.name == "Jitka Kolarova", "with one unknown voice, that voice is the one participant")
        let both = Notetaker.soleRemote(voices, known: ["S2": "Jan Šebek"], participants: ["Jitka Kolarova", "Jan Šebek"])
        check(both?.cluster == "S1" && both?.name == "Jitka Kolarova", "the last participant not known by voice names the last unknown voice")
        check(Notetaker.soleRemote(voices, known: [:], participants: ["Jitka Kolarova"]) == nil,
              "two unknown remote voices are not both the one participant")
        check(Notetaker.soleRemote(["S1": 60, "S2": 3], known: [:], participants: ["Anna Malá"])?.cluster == "S1",
              "a few seconds of a second voice do not count")
        check(Notetaker.soleRemote(["S1": 90, "S2": 15], known: [:], participants: ["Anna Malá"])?.cluster == "S1",
              "one person split into a big and a small cluster: the big one takes the name")
        check(Notetaker.soleRemote(["S1": 60], known: [:], participants: ["Anna Malá", "Petr Sokol"]) == nil,
              "with two free names no voice is named by the list")

        // Attribution, 2026-11-23: one name in every sample, two remote voices. Nothing is renamed.
        typealias Line = SpeakerAttribution.Line
        typealias Sample = SpeakingWatch.Sample
        let constant = stride(from: 0.0, through: 236, by: 2).map { Sample(t: $0, names: ["Jitka Kolarova"]) }
        let meeting = [Line(label: "Host 1", time: 0), Line(label: "Host 1", time: 11), Line(label: "Jan Šebek", time: 91),
                       Line(label: "Jan Šebek", time: 99), Line(label: "Osoba 2", time: 88), Line(label: "Osoba 2", time: 171),
                       Line(label: "Ostatní", time: 160)]
        check(SpeakerAttribution.plan(lines: meeting, samples: constant, owner: "Jiří Novák") == SpeakerAttribution.Plan(),
              "a timeline with one name all the time renames nothing when the voices are several")
        // Informative timeline: each voice takes the name its lines agree on; a saved person keeps the name.
        var samples: [Sample] = []
        for t in stride(from: 0.0, to: 40, by: 2) { samples.append(Sample(t: t, names: ["Anna Malá"])) }
        for t in stride(from: 40.0, to: 80, by: 2) { samples.append(Sample(t: t, names: ["Petr Sokol"])) }
        for t in stride(from: 80.0, to: 100, by: 2) { samples.append(Sample(t: t, names: ["Jan Šebek"])) }
        let lines = [Line(label: "Host 1", time: 4), Line(label: "Host 1", time: 20), Line(label: "Host 1", time: 46),
                     Line(label: "Host 2", time: 50), Line(label: "Host 2", time: 60), Line(label: "Ostatní", time: 70),
                     Line(label: "Jan Šebek", time: 84), Line(label: "Host 3", time: 90), Line(label: "Já", time: 30)]
        let plan = SpeakerAttribution.plan(lines: lines, samples: samples, owner: "Jiří Novák")
        check(plan.labels == ["Host 1": "Anna Malá", "Host 2": "Petr Sokol"], "each voice takes the name most of its lines agree on")
        check(plan.lines == [5: "Petr Sokol"], "an unassigned line takes the one speaker at its time")
        check(plan.labels["Host 3"] == nil, "a name already in the transcript is not given to a second voice")
        // Two voices that agree on one name: the voice with more lines gets it, the other keeps its number.
        let split = [Line(label: "Host 1", time: 2), Line(label: "Host 1", time: 10), Line(label: "Host 1", time: 20),
                     Line(label: "Host 2", time: 30), Line(label: "Host 3", time: 50), Line(label: "Host 3", time: 60)]
        let shared = SpeakerAttribution.plan(lines: split, samples: samples, owner: nil)
        check(shared.labels["Host 1"] == "Anna Malá" && shared.labels["Host 2"] == nil && shared.labels["Host 3"] == "Petr Sokol",
              "one name goes to one voice only")
    }

    /// Feedback: JSON round trip, outbox → sent in a temporary folder, failures kept, log redaction, no sender by default.
    static func feedbackRules() {
        let item = FeedbackItem.make(kind: .idea, message: "  Chtěl bych tmavší lištu.\n", name: " ", contact: nil,
                                     diagnostics: "řádek", created: Date(timeIntervalSince1970: 1_800_000_000))
        check(item.message == "Chtěl bych tmavší lištu." && item.name == nil, "feedback: message trimmed, blank name dropped")
        let decoded = (try? FeedbackItem.encoder.encode(item))
            .flatMap { try? FeedbackItem.decoder.decode(FeedbackItem.self, from: $0) }
        check(decoded == item, "feedback: item survives a JSON round trip")

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-feedback-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let outbox = FeedbackOutbox(folder: folder)
        let saved = try? outbox.save(item)
        check(saved?.deletingLastPathComponent().lastPathComponent == "outbox"
              && saved?.lastPathComponent.hasSuffix("-\(item.id.uuidString.prefix(8).lowercased()).json") == true,
              "feedback: saved into outbox/ as <time>-<id prefix>.json")
        let pending = outbox.pending()
        check(pending.count == 1 && pending.first?.item == item, "feedback: saved item is pending")
        if let url = pending.first?.url { try? outbox.markSent(url) }
        check(outbox.pending().isEmpty, "feedback: a sent item leaves the outbox")
        let sentFiles = (try? FileManager.default.contentsOfDirectory(atPath: outbox.sentFolder.path)) ?? []
        check(sentFiles == [FeedbackOutbox.fileName(for: item)], "feedback: a sent item lands in sent/")

        // One item the sender accepts, one it refuses: the refused one waits for the next try.
        let good = FeedbackItem.make(kind: .bug, message: "projde", name: nil, diagnostics: nil)
        let bad = FeedbackItem.make(kind: .bug, message: "neprojde", name: nil, diagnostics: nil)
        _ = try? outbox.save(good)
        _ = try? outbox.save(bad)
        let done = DispatchSemaphore(value: 0)
        let box = FlushBox()
        Task.detached {
            box.result = await outbox.flush(sender: RefusingSender(refused: bad.id))
            box.unsent = await outbox.flush(sender: nil)
            done.signal()
        }
        done.wait()
        check(box.result == FeedbackOutbox.FlushResult(sent: 1, failed: 1), "feedback: flush sends what it can and counts failures")
        check(outbox.pending().map(\.item.id) == [bad.id], "feedback: a failed item stays in the outbox")
        check(box.unsent == FeedbackOutbox.FlushResult(), "feedback: without a sender nothing is sent")

        // Two flushes at once (launch and a submit) send each item once, and neither counts a failure.
        let raceFolder = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-feedback-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: raceFolder) }
        let raceOutbox = FeedbackOutbox(folder: raceFolder)
        for text in ["jedna", "dvě", "tři"] {
            _ = try? raceOutbox.save(FeedbackItem.make(kind: .other, message: text, name: nil, diagnostics: nil))
        }
        let counter = CountingSender()
        let flusher = FeedbackFlusher()
        let raced = DispatchSemaphore(value: 0)
        let raceBox = FlushBox()
        Task.detached {
            async let first = flusher.flush(raceOutbox, sender: counter)
            async let second = flusher.flush(raceOutbox, sender: counter)
            let results = await [first, second]
            raceBox.result = FeedbackOutbox.FlushResult(sent: results.map(\.sent).reduce(0, +),
                                                        failed: results.map(\.failed).reduce(0, +))
            raced.signal()
        }
        raced.wait()
        check(counter.count == 3 && raceBox.result == FeedbackOutbox.FlushResult(sent: 3, failed: 0)
              && raceOutbox.pending().isEmpty,
              "feedback: concurrent flushes send each item once")

        let log = [
            "2026-12-01 23:59:59.000 dokončení záznamu, který začal před čteným koncem: Jan Novák",
            "2026-12-02 10:00:00.000 [diktát] zahozen šum, znaků 12",
            "2026-12-02 10:00:01.000 [teams] okna: Porada s Janem Novákem | Microsoft Teams",
            "2026-12-02 10:00:02.000 [hovor] okno hovoru: Jan Novák",
            "2026-12-02 10:00:03.000 [kalendář] pozvánka od jan.novak@example.com a Petra.K@firma.cz",
            "2026-12-02 10:00:04.000 [tep] paměť=200 MB nahrávání=true soubor=schuzka-2026-12-02_10-00 Porada s Janem.md hovor=Porada s Janem",
            "2026-12-02 10:00:05.000 [mluvčí] pojmenován S2 → Jan Novák",
            "2026-12-02 10:00:06.000 [mluvčí-strom] strom:",
            "  dlaždice: Jan Novák",
            "  dlaždice: Petra Králová",
            "2026-12-02 10:00:07.000 [učení] Porada s Janem: S1 → Jan Novák",
            "2026-12-02 10:00:08.000 [název] schuzka-2026-12-02_10-00.md: z kalendáře Porada → Porada s Janem",
            "2026-12-02 10:00:09.000 [schůzka] start titul=Porada s Janem auto=true soubor=-",
            "2026-12-02 10:00:10.000 [souhrn] start auto: schuzka-2026-12-02_10-00 Porada s Janem.md",
            "2026-12-02 10:00:11.000 [nová-kategorie] Jan Novák",
            "2026-12-02 10:00:12.000 [diktát] zahozen šum, znaků 40 rms=0.0002 délka=3.1 s začátek=\"Ahoj Petře, posílám\"",
            "2026-12-02 10:00:13.000 [zvuk] wav uložen: schuzka-2026-12-02_10-00 Porada s Janem.wav vzorků=10/10 bajtů=99",
            "2026-12-02 10:00:14.000 [výjimka] NSRangeException: mimo rozsah",
            "0   Dictum  0x0001 AppModel.save + 12",
            "2026-12-02 10:00:15.000 [chyba] Soubor /Users/jan.novak/Documents/x.md nelze uložit",
        ]
        let redacted = FeedbackDiagnostics.redact(log)
        let leaked = redacted.filter { $0.contains("Nov") || $0.contains("Král") || $0.contains("Porada") || $0.contains("Petř") }
        check(leaked.isEmpty, "feedback: no names or meeting titles reach the attachment")
        check(!redacted.contains { $0.contains("[teams]") || $0.contains("[hovor]") || $0.contains("[mluvčí")
                  || $0.contains("[učení]") || $0.contains("[název]") || $0.contains("[schůzka]") || $0.contains("[souhrn]") },
              "feedback: categories with names and titles are dropped")
        check(!redacted.contains { $0.contains("[nová-kategorie]") }, "feedback: an unknown category is dropped")
        check(!redacted.contains { $0.hasPrefix("  dlaždice") }, "feedback: continuation lines go with their entry")
        check(redacted.first == log[1], "feedback: lines before the first entry are dropped, others kept as they are")
        check(redacted.contains("2026-12-02 10:00:03.000 [kalendář] pozvánka od <e-mail> a <e-mail>"),
              "feedback: e-mail addresses are masked")
        check(redacted.contains("2026-12-02 10:00:04.000 [tep] paměť=200 MB nahrávání=true soubor=<skryto> hovor=<skryto>"),
              "feedback: the file and call title in the heartbeat are hidden")
        check(redacted.contains("2026-12-02 10:00:12.000 [diktát] zahozen šum, znaků 40 rms=0.0002 délka=3.1 s začátek=<skryto>"),
              "feedback: the start of a dropped dictation is hidden")
        check(redacted.contains("2026-12-02 10:00:13.000 [zvuk] wav uložen: schuzka-2026-12-02_10-00.wav vzorků=10/10 bajtů=99"),
              "feedback: meeting file names keep the date, lose the title")
        check(redacted.contains("0   Dictum  0x0001 AppModel.save + 12"), "feedback: a backtrace stays with its exception")
        check(redacted.last == "2026-12-02 10:00:15.000 [chyba] Soubor /Users/<uživatel>/Documents/x.md nelze uložit",
              "feedback: the account name in paths is hidden")

        check(FeedbackSending.resolve(info: [:]) == nil, "feedback: no sender without the Info.plist key")
        let hidden = FeedbackSending.hideToken("github_pat_ABC123")
        check(!hidden.contains("github_pat") && FeedbackSending.revealToken(hidden) == "github_pat_ABC123",
              "feedback: the stored token round-trips and is not plain text")
        // What make-app.sh 0.8 stored: base64 of the reversed token plus the newline `rev` adds.
        let withNewline = Data((String("github_pat_ABC123".reversed()) + "\n").utf8).base64EncodedString()
        check(FeedbackSending.revealToken(withNewline) == "github_pat_ABC123", "feedback: a newline stored with the token is dropped")
        check(FeedbackSending.resolve(info: [FeedbackSending.endpointKey: "owner/repo"]) == nil,
              "feedback: no sender without the token")
        check(FeedbackSending.resolve(info: [FeedbackSending.endpointKey: "owner", FeedbackSending.tokenKey: hidden]) == nil,
              "feedback: no sender for a malformed repository")
        let github = FeedbackSending.resolve(info: [FeedbackSending.endpointKey: "owner/repo",
                                                    FeedbackSending.tokenKey: hidden]) as? GitHubFeedbackSender
        check(github?.repo == "owner/repo" && github?.token == "github_pat_ABC123", "feedback: repository and token make a GitHub sender")
        check((Bundle.main.object(forInfoDictionaryKey: FeedbackSending.endpointKey) as? String) == "jirin1997-wq/dictum-feedback",
              "feedback: the shipped Info.plist names the feedback repository")
        let issueItem = FeedbackItem.make(kind: .bug, message: String(repeating: "Dlouhý první řádek ", count: 6) + "\nDruhý řádek",
                                          name: nil, diagnostics: "2026-12-02 10:00:00.000 [start] ~~~~ konec")
        let issue = GitHubFeedbackSender.issue(for: issueItem)
        check((issue["title"] ?? "").hasPrefix("[Chyba] Dlouhý") && (issue["title"] ?? "").count <= 79 && (issue["title"] ?? "").hasSuffix("…"),
              "feedback: the issue title is the kind and the shortened first line")
        let issueBody = issue["body"] ?? ""
        check(issueBody.contains("Druhý řádek") && issueBody.contains("- Od: neuvedeno") && issueBody.contains(issueItem.id.uuidString),
              "feedback: the issue body has the message, sender and id")
        check(issueBody.contains("<details>") && !issueBody.contains("[start] ~~~~"),
              "feedback: diagnostics are folded and cannot close their fence")
    }

    private final class FlushBox: @unchecked Sendable {
        var result = FeedbackOutbox.FlushResult()
        var unsent = FeedbackOutbox.FlushResult(sent: -1)
    }

    /// Counts deliveries, slowly enough that two flushes would overlap without FeedbackFlusher.
    private final class CountingSender: FeedbackSender, @unchecked Sendable {
        private let lock = NSLock()
        private var sent = 0
        var count: Int { lock.withLock { sent } }
        func send(_ item: FeedbackItem) async throws {
            try await Task.sleep(nanoseconds: 20_000_000)
            lock.withLock { sent += 1 }
        }
    }

    private struct RefusingSender: FeedbackSender {
        let refused: UUID
        func send(_ item: FeedbackItem) async throws {
            if item.id == refused { throw CocoaError(.fileWriteUnknown) }
        }
    }

    static func diagnosticsBasics() {
        check(Diagnostics.residentMegabytes() > 0, "the process reports its resident memory")
        check(Diagnostics.report().hasPrefix("Dictum "), "the diagnostics report starts with the app version")
    }

    static func meetingMerge() {
        check(MeetingMerge.clock(65) == "01:05", "a merged clock keeps mm:ss")
        check(MeetingMerge.clock(3_725) == "62:05", "minutes above 59 stay minutes, not hours")
        check(MeetingMerge.seconds(fromClock: "09:07") == 547, "clock text turns into seconds")
        check(MeetingMerge.shift(line: "**Ostatní** _00:04_: ahoj", by: 60) == "**Ostatní** _01:04_: ahoj",
              "a transcript line moves by the offset, text kept")
        check(MeetingMerge.shift(line: "# Nadpis", by: 60) == nil, "a heading is not a transcript line")
        check(MeetingMerge.placement(wallStart: 60, elapsed: 12) == 60, "a later part starts at its wall-clock time")
        check(MeetingMerge.placement(wallStart: 10, elapsed: 12) == 12, "overlapping parts are placed right after the previous one")
        let merged = MeetingMerge.mergedMarkdown(heading: "# Porada · 18. 11. 2026 9:01", parts: [
            (markdown: "# Porada\n\n**Já** _00:10_: první\n\n", offset: 0),
            (markdown: "# Porada\n\n**Ostatní** _00:05_: druhý\n\n", offset: 900)
        ])
        check(merged.contains("**Ostatní** _15:05_: druhý"), "the second part keeps the call clock")
        check(merged.hasPrefix("# Porada · 18. 11. 2026 9:01\n\n"), "the merged transcript keeps the first heading")
        check(!merged.contains("\n# Porada\n"), "the second heading is not copied")
        mergeFiles()
    }

    /// Two real parts in a temporary folder: silence fills the gap, lines move, sidecars combine.
    static func mergeFiles() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-merge-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = folder.appendingPathComponent("schuzka-a.md")
        let second = folder.appendingPathComponent("schuzka-b.md")
        let heading = "# Porada · 18. 11. 2026 9:00\n\n"
        try? (heading + "**Já** _00:00_: první\n\n").write(to: first, atomically: true, encoding: .utf8)
        try? (heading + "**Ostatní** _00:00_: druhý\n\n").write(to: second, atomically: true, encoding: .utf8)
        let rate = Int(AudioFile.sampleRate)
        try? AudioFile.write(mic: [Float](repeating: 0.1, count: rate), system: [Float](repeating: 0.2, count: rate),
                             to: Notetaker.audioURL(for: first))
        try? AudioFile.write(mic: [Float](repeating: 0.3, count: 2 * rate), system: [Float](repeating: 0.4, count: 2 * rate),
                             to: Notetaker.audioURL(for: second))
        TeamsParticipants.save(["Petr"], for: first)
        TeamsParticipants.save(["Anna", "Petr"], for: second)

        let start = Date(timeIntervalSince1970: 1_000_000)
        let parts = [
            MeetingMerge.Part(transcript: second, start: start.addingTimeInterval(60)),
            MeetingMerge.Part(transcript: first, start: start)
        ]
        var discarded: [URL] = []
        guard let merged = try? MeetingMerge.merge(parts, discard: { discarded.append($0) }),
              let text = try? String(contentsOf: merged, encoding: .utf8),
              let audio = try? AudioFile.read(from: Notetaker.audioURL(for: merged)) else {
            check(false, "two parts merge into one transcript and audio")
            return
        }
        check(merged == first, "the merged meeting keeps the earliest file")
        check(text.hasPrefix(heading), "the merged transcript keeps the first heading")
        check(text.contains("**Já** _00:00_: první") && text.contains("**Ostatní** _01:00_: druhý"),
              "the second part is placed at its call time, +60 s")
        check(audio.mic.count == 62 * rate && audio.system.count == 62 * rate,
              "merged audio is 62 s: first part, silence to 60 s, second part")
        check(abs(audio.mic[rate / 2] - 0.1) < 0.001 && abs(audio.mic[61 * rate] - 0.3) < 0.001 && abs(audio.mic[30 * rate]) < 0.001,
              "audio keeps each part and fills the gap with silence")
        check(TeamsParticipants.load(for: merged) == ["Petr", "Anna"], "participants of both parts, no duplicates")
        // Its participants file goes too (2026-12-01: participants and name origin are companions); the names are in the first.
        check(discarded.contains(second) && discarded.contains(Notetaker.audioURL(for: second))
              && discarded.allSatisfy { $0.lastPathComponent.hasPrefix(second.deletingPathExtension().lastPathComponent) },
              "the later part's transcript and audio go to the discard step")
    }

    static func dictationKeys() {
        let combo = DictationKey.combination(keyCode: 2, flags: [.control, .option], keyName: "D")
        check(combo?.label == "⌃⌥D", "a combination with two modifiers is labelled ⌃⌥D")
        check(DictationKey.combination(keyCode: 2, flags: [], keyName: "D") == nil, "a key without a modifier is refused")
        check(DictationKey.combination(keyCode: 2, flags: [.function], keyName: "D") == nil, "fn alone does not make a combination")
        check(DictationKey.combination(keyCode: 53, flags: [.command], keyName: "Esc") == nil, "Escape is never a dictation key")
        check(DictationKey.combination(keyCode: 2, flags: [.command], keyName: nil) == nil, "a key without a name is refused")
        check(DictationKey.modifierOnly(keyCode: 61)?.isModifierOnly == true, "a right Option key can be the dictation key alone")
        check(DictationKey.modifierOnly(keyCode: 57) == nil, "Caps Lock cannot be the dictation key (it toggles)")
        check(DictationKey.modifierOnly(keyCode: 0) == nil, "a letter key is not a modifier")
        check(DictationKey.keyName(keyCode: 49, characters: " ") == "Space", "Space has the name Space")
        check(DictationKey.keyName(keyCode: 2, characters: "d") == "D", "a typed letter is shown in upper case")
        check(DictationKey.keyName(keyCode: 122, characters: nil) == "F1", "F1 has its own name")
        check(DictationKey.keyName(keyCode: 0, characters: "\u{7F}") == nil, "a control character has no name")
        if let combo {
            check(combo.carbonModifiers == UInt32(controlKey) | UInt32(optionKey), "the Carbon mask keeps ⌃ and ⌥")
        }
        if let data = try? JSONEncoder().encode(combo), let back = try? JSONDecoder().decode(DictationKey.self, from: data) {
            check(back == combo, "a saved dictation key loads back unchanged")
        } else {
            check(false, "a saved dictation key encodes and decodes")
        }
    }

    /// Draws a sample of the bundled fonts to a PNG (DICTUM_FONT_SAMPLE=<path>), to check weights and Czech diacritics.
    static func renderFontSample(to path: String) {
        let lines: [(String, String, CGFloat, NSFont.Weight)] = [
            ("Geist", "Schůzky · Přehled 104", 44, .bold),
            ("Geist", "Žluťoučký kůň úpěl ďábelské ódy", 26, .semibold),
            ("Inter", "Příliš žluťoučký kůň úpěl ďábelské ódy. 0123456789", 16, .regular),
            ("Inter", "Spustit Notetaker · Minulé poznámky · Nastavení", 14, .semibold)
        ]
        let size = NSSize(width: 900, height: 260)
        let image = NSImage(size: size, flipped: true) { _ in
            NSColor.white.setFill()
            NSRect(origin: .zero, size: size).fill()
            var y: CGFloat = 20
            for (family, text, pointSize, weight) in lines {
                let descriptor = NSFontDescriptor(fontAttributes: [
                    .family: family,
                    .traits: [NSFontDescriptor.TraitKey.weight: weight]
                ])
                let font = NSFont(descriptor: descriptor, size: pointSize) ?? .systemFont(ofSize: pointSize)
                let label = "\(text)   [\(font.familyName ?? "?") \(font.fontName)]"
                (label as NSString).draw(at: NSPoint(x: 20, y: y), withAttributes: [.font: font, .foregroundColor: NSColor.black])
                y += pointSize * 1.5
            }
            return true
        }
        if let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: path))
        }
    }

    /// Loudspeaker bleed (BleedGate): synthetic speech, the call played into the mic 0.3 s late.
    static func bleedGate() {
        func speech(_ seconds: Double, seed: UInt64, level: Float) -> [Float] {
            var state = seed
            func rnd() -> Float { state = state &* 6364136223846793005 &+ 1442695040888963407; return Float(Int64(bitPattern: state >> 11) % 2000) / 1000 - 1 }
            var gate: Float = 0
            return (0..<Int(seconds * 16_000)).map { i in
                if i % 2_400 == 0 { gate = rnd() > -0.2 ? 1 : 0.02 }
                return rnd() * level * gate
            }
        }
        var system = speech(60, seed: 7, level: 0.1)
        for i in 30 * 16_000..<40 * 16_000 { system[i] = 0 }
        let lag = 4_800
        var mic = [Float](repeating: 0, count: system.count)
        for i in lag..<mic.count { mic[i] = system[i - lag] * 0.9 }
        let me = speech(60, seed: 99, level: 0.25)
        for i in 30 * 16_000..<40 * 16_000 { mic[i] += me[i] }
        for i in 50 * 16_000..<55 * 16_000 { mic[i] += me[i] * 1.6 }
        let a = BleedGate.analyse(mic: mic, system: system)
        check(!a.lags.isEmpty && a.lags.allSatisfy { abs($0.lag + lag) <= 1_600 }, "bleed: the lag map finds the loudspeaker delay")
        check(BleedGate.share(of: (2 * 16_000)..<(28 * 16_000), in: a.mask) > 0.9, "bleed: the call on the mic is bleed")
        check(BleedGate.share(of: (31 * 16_000)..<(39 * 16_000), in: a.mask) < 0.1, "bleed: the user alone is not bleed")
        check(BleedGate.share(of: (51 * 16_000)..<(54 * 16_000), in: a.mask) < 0.2, "bleed: the user over the call is not bleed")
        check(BleedGate.analyse(mic: me, system: system).mask.allSatisfy { !$0 }, "bleed: with headphones nothing is bleed")
        // 2 s of system audio lost at 50 s of a 120 s call: found after the drift too (lag map ±40 s).
        let long = speech(120, seed: 11, level: 0.1)
        var longMic = [Float](repeating: 0, count: long.count)
        for i in lag..<long.count { longMic[i] = long[i - lag] * 0.9 }
        var drifted = Array(long[0..<(50 * 16_000)]) + Array(long[(52 * 16_000)...])
        drifted += [Float](repeating: 0, count: long.count - drifted.count)
        check(BleedGate.share(of: (75 * 16_000)..<(110 * 16_000), in: BleedGate.analyse(mic: longMic, system: drifted).mask) > 0.8,
              "bleed: found after the channels drifted apart")
        // Live chunks: nothing is gated until the bleed level is known, then the call goes and the user stays.
        let first = BleedGate.liveMask(chunk: Array(mic[(2 * 16_000)..<(12 * 16_000)]), system: system, start: 2 * 16_000, gainDB: nil)
        check(!first.mask.contains(true) && first.reference.count >= 3, "bleed live: nothing gated before the level is learned")
        let gain = BleedGate.liveGain(first.reference)
        let later = BleedGate.liveMask(chunk: Array(mic[(14 * 16_000)..<(24 * 16_000)]), system: system, start: 14 * 16_000, gainDB: gain)
        check(Double(later.mask.filter { $0 }.count) / Double(max(1, later.mask.count)) > 0.8, "bleed live: a loudspeaker chunk is silenced")
        let alone = BleedGate.liveMask(chunk: Array(mic[(30 * 16_000)..<(40 * 16_000)]), system: system, start: 30 * 16_000, gainDB: gain)
        check(!alone.mask.contains(true), "bleed live: the user alone is kept")
        let over = BleedGate.liveMask(chunk: Array(mic[(48 * 16_000)..<(58 * 16_000)]), system: system, start: 48 * 16_000, gainDB: gain)
        check(over.mask.count == 20 && over.mask[6..<12].filter { $0 }.count <= 1, "bleed live: the user over the call is kept")
    }

    /// System audio that skipped time is filled with silence, so both channels stay on one timeline.
    static func captureGaps() {
        func t(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 48_000) }
        check(ScreenAudioCapture.gapSamples(expected: nil, actual: t(5)) == 0, "capture: the first buffer has no gap")
        check(ScreenAudioCapture.gapSamples(expected: t(10), actual: t(10.05)) == 0, "capture: jitter is no gap")
        check(ScreenAudioCapture.gapSamples(expected: t(10), actual: t(12)) == 32_000, "capture: 2 s lost become 2 s of silence")
        check(ScreenAudioCapture.gapSamples(expected: t(10), actual: t(9)) == 0
              && ScreenAudioCapture.gapSamples(expected: t(10), actual: t(400)) == 0, "capture: a clock that goes back or jumps is no gap")
        check(Notetaker.diarizationDeadline(samples: 93 * 60 * 16_000) > 1_500 && Notetaker.diarizationDeadline(samples: 0) == 120,
              "refine: the clustering deadline grows with the recording")
    }

    static func voicesAndChannels() {
        func voice(_ seed: Float) -> [Float] { (0..<64).map { sin(Float($0) * seed) } }
        let crowd = LiveVoices()
        let labels = Set((0..<30).map { crowd.label(for: voice(Float($0) * 0.71 + 0.2), prefix: "Osoba", first: nil, named: []) })
        check(labels.count <= LiveVoices.maxNumbered && labels.allSatisfy { $0.hasPrefix("Osoba ") }, "live: never more than six numbered voices")
        check(SpeakerUnify.crossesChannels("Osoba 2", "Host 1") && SpeakerUnify.crossesChannels("Ostatní", "Osoba 1")
              && !SpeakerUnify.crossesChannels("Host 3", "Jan Šebek") && !SpeakerUnify.crossesChannels("Host 1", "Host 2"),
              "channels: Osoba is the mic, Host/Ostatní the call, names either")
        typealias Line = SpeakerAttribution.Line
        typealias Sample = SpeakingWatch.Sample
        let lines = [Line(label: "Osoba 2", time: 10), Line(label: "Osoba 2", time: 20), Line(label: "Host 1", time: 30), Line(label: "Host 1", time: 40)]
        let samples = [Sample(t: 10, names: ["Jan Šebek"]), Sample(t: 20, names: ["Jan Šebek"]),
                       Sample(t: 30, names: ["Jitka Kolarova"]), Sample(t: 40, names: ["Jitka Kolarova"])]
        let plan = SpeakerAttribution.plan(lines: lines, samples: samples, owner: nil)
        check(plan.labels["Osoba 2"] == nil && plan.labels["Host 1"] == "Jitka Kolarova", "attribution: a microphone voice never gets a Teams name")
        check(Notetaker.echoFlags([(isMe: false, time: 300, text: "Jo, hele, pochopil jsem"),
                                   (isMe: true, time: 301, text: "Jo, hele, to jsem pochopil, proto jsem odepsal Petrovi hned ráno")]) == [true, true],
              "echo: a short remote line does not remove the user's long line")
    }

    static func cleanupRules() {
        check(TranscriptCleanup.isStockLine("Thank you.") && TranscriptCleanup.isStockLine("Thank you. Thank you.")
              && TranscriptCleanup.isStockLine("Danke schön."), "stock lines are recognised")
        check(!TranscriptCleanup.isStockLine("Thank you, Petře, pošli to.") && !TranscriptCleanup.isStockLine("Jo.")
              && !TranscriptCleanup.isStockLine("Okay.") && !TranscriptCleanup.isStockLine("Čau."), "sentences, assent and greetings are no stock lines")
        check(TranscriptCleanup.hasNoWords("- -") && TranscriptCleanup.hasNoWords("...") && !TranscriptCleanup.hasNoWords("1"), "lines without words")
        let items: [(label: String, time: TimeInterval, text: String)] = [
            (label: "Ostatní", time: 171, text: "Takže..."), (label: "Osoba 2", time: 171, text: "Takže"),
            (label: "Ostatní", time: 220, text: "Okay."), (label: "Osoba 2", time: 221, text: "OK."),
            (label: "Já", time: 300, text: "OK."), (label: "Host 1", time: 299, text: "OK."),
            (label: "Osoba 1", time: 400, text: "Jo.")]
        check(TranscriptCleanup.shortEchoes(items) == [1, 3], "short loudspeaker copies go; the user's OK and a lone Jo stay")
        let call = """
        # T

        **Host 1** _00:10_: Dobře, tak to pošleme klientovi do pátku.

        **Osoba 2** _00:11_: dobře tak to pošleme klientovi do pátku

        **Ostatní** _02:51_: Takže...

        **Osoba 2** _02:51_: Takže

        **Ostatní** _03:51_: Thank you.

        **Osoba 2** _03:57_: -

        **Já** _04:00_: Jo, já to ještě projdu a pošlu ti to zítra.
        """
        let cleaned = TranscriptCleanup.clean(call)
        check(cleaned.noise == 2 && cleaned.echo == 2 && cleaned.text.contains("projdu") && cleaned.text.contains("Takže...")
              && cleaned.text.contains("klientovi do pátku.") && !cleaned.text.contains("Thank you") && !cleaned.text.contains("\n\n\n"),
              "cleanup of a call: stock and empty lines, the loudspeaker copies go (\(cleaned.noise)/\(cleaned.echo))")
        let english = "# T\n\n**Host 1** _00:10_: We will send the numbers tomorrow morning.\n\n**Host 2** _00:12_: Sounds good to me then.\n\n**Host 1** _00:14_: Thank you.\n"
        check(TranscriptCleanup.clean(english).noise == 0, "an English meeting keeps its Thank you")
        let englishCall = """
        # T

        **Host 2** _09:20_: We need to know how many messages we

        **Ostatní** _09:25_: or how many

        **Ostatní** _09:40_: Thank you.

        **Osoba 1** _09:41_: *Loud noise* *Ladies* Thank you. Thank you.

        **Host 1** _09:50_: *laughter* Okay, let's go on with the journeys today.

        **Ostatní** _09:55_: Yeah.

        **Host 1** _10:00_: Thank you.

        **Já** _10:05_: Thank you, see you next week everybody.
        """
        let cleanedCall = TranscriptCleanup.clean(englishCall).text
        check(!cleanedCall.contains("_09:40_") && !cleanedCall.contains("_09:41_"),
              "an English call: Whisper's Thank you under Ostatní and Osoba N goes")
        check(cleanedCall.contains("**Host 1** _10:00_: Thank you.") && cleanedCall.contains("Thank you, see you"),
              "an English call: Thank you of a real voice stays")
        check(cleanedCall.contains("**Host 1** _09:50_: Okay, let's go on"), "sound tags go, the speech stays")
        check(cleanedCall.contains("how many messages we or how many") && !cleanedCall.contains("_09:25_"),
              "a sentence cut into Ostatní goes back to the line it continues")
        check(cleanedCall.contains("**Ostatní** _09:55_: Yeah."), "assent under Ostatní stays")
        check(!TranscriptCleanup.continuesSentence(previous: "That is all for today.", next: "and then"),
              "a finished sentence is not continued")
        check(!TranscriptCleanup.continuesSentence(previous: "a jestli by třeba", next: "uh-huh"),
              "a backchannel is not joined to the speaker's sentence")
        check(!TranscriptCleanup.continuesSentence(previous: "ale neměl byt", next: "jo Thank you."),
              "assent with thanks is not joined")
        check(TranscriptCleanup.joinedSentence("Můžeš to udělat, jak jsi to", "jak jsi to měl.") == "Můžeš to udělat, jak jsi to měl.",
              "words repeated at the seam are kept once")
    }


    /// Numbers of the Overview's meetings tab: transcript digest, totals, my share, people, weekdays, series.
    static func meetingStatsRules() {
        let md = """
        # Weekly · 1. 12. 2026 10:00

        **Já** _00:00_: Ahoj všichni, začneme.

        **Roman Bílý** _00:10_: Dobře.

        **Já** _00:15_: A ještě jedna věc

        **Osoba 2** _01:00_: Jo.
        """
        let digest = MeetingRecord.digest(md)
        // Já: 3 words (1.2 s) before a 10 s gap get 2.8 s, 4 words before a 45 s gap 3.4 s; Roman: 1 word, 1.6 s.
        check(near(digest.speaking["Já"] ?? 0, 6.2) && near(digest.speaking["Roman Bílý"] ?? 0, 1.6),
              "a line is credited until the next one starts, at most 1.5 × its words plus 1 s")
        check(near(digest.speaking["Osoba 2"] ?? 0, 0.4) && near(digest.duration, 60.4),
              "the last line counts by its words and ends the meeting")
        check(MeetingRecord.parseLine("**Já** _123:05_: Dlouhá schůzka.")?.time == 7385, "minutes over 99 are read")
        check(MeetingRecord.parseLine("# Weekly · 1. 12. 2026") == nil && MeetingRecord.parseLine("**tučně** v textu") == nil,
              "a heading or bold text is not a transcript line")
        check(MeetingRecord.digest("").duration == 0, "an empty transcript has no length")
        // Microphone and call lines interleave out of order: the credited time never runs past the meeting.
        let words = Array(repeating: "slovo", count: 30).joined(separator: " ")
        let interleaved = (0..<20).map { i in
            "**\(i % 2 == 0 ? "Já" : "Petra Malá")** _00:\(String(format: "%02d", i % 2 == 0 ? i : i - 3))_: \(words)"
        }.joined(separator: "\n\n")
        let mixed = MeetingRecord.digest(interleaved)
        check(mixed.speaking.values.reduce(0, +) <= mixed.duration + 1e-6, "interleaved channels never credit more than the meeting lasts")
        let fragment = MeetingRecord.digest("""
        **Roman Bílý** _00:00_: \(Array(repeating: "slovo", count: 50).joined(separator: " "))

        **Ostatní** _00:20_: Jo jo.

        **Já** _00:40_: Dobře, díky.
        """)
        check((fragment.speaking["Ostatní"] ?? 0) <= 2.2 + 1e-6 && near(fragment.speaking["Roman Bílý"] ?? 0, 20),
              "a two-word fragment between lines 20 s apart is not inflated to 20 s")
        let shares = MeetingRecord.speechShares([(speaker: "Já", clock: "00:00", text: "a b c d"), (speaker: "Roman Bílý", clock: "00:10", text: "x y")])
        check(near(shares["Já"] ?? 0, 3.4 / 4.2) && near(shares.values.reduce(0, +), 1),
              "the speaker chips use the same speaking time as the Overview")

        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        func at(_ day: Int, _ month: Int, _ hour: Int) -> Date {
            utc.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour))!
        }
        let url = { (name: String) in URL(fileURLWithPath: "/tmp/\(name).md") }
        let records = [
            // Monday, this week.
            MeetingRecord(url: url("a"), title: "Weekly CRM", start: at(30, 11, 9), duration: 3600,
                          speaking: ["Já": 600, "Roman Bílý": 1200, "Osoba 2": 300, "Host 1": 100],
                          participants: ["Bílý Roman", "Simona Horáková", "Jiří Novák"]),
            // Tuesday, this week.
            MeetingRecord(url: url("b"), title: "weekly crm", start: at(1, 12, 10), duration: 1800,
                          speaking: ["Já": 900, "Simona Horakova": 600, "Ostatní": 300]),
            // Tuesday, three weeks back: neither this nor last week.
            MeetingRecord(url: url("c"), title: nil, start: at(17, 11, 14), duration: 5400,
                          speaking: ["Já": 1000, "Jan Šebek": 2000]),
            // Wednesday, last week; a free/busy placeholder name is no series.
            MeetingRecord(url: url("d"), title: "Tentative", start: at(25, 11, 8), duration: 600,
                          speaking: ["Jiri Novak": 200, "Roman Bílý": 100])
        ]
        let stats = MeetingStats.compute(from: records, owner: "Jiří Novák", now: at(3, 12, 12), calendar: utc)
        check(stats.count == 4 && near(stats.totalSeconds, 11400) && near(stats.averageSeconds, 2850),
              "meeting count, recorded time and average")
        check(stats.lastWeekCount == 2 && near(stats.lastWeekSeconds, 5400) && stats.previousWeekCount == 1,
              "the last 7 days and the 7 days before")
        check(near(stats.mySeconds, 2700) && near(stats.speakingSeconds, 7300) && near(stats.myShare ?? 0, 2700.0 / 7300),
              "my share counts Já and my own name against all speech")
        check(stats.people.map(\.name) == ["Roman Bílý", "Simona Horáková", "Jan Šebek"] && stats.peopleCount == 3,
              "people ranked by meetings together, without me and without generic labels")
        check(stats.people.first?.meetings == 2 && near(stats.people.first?.seconds ?? 0, 1300),
              "a participant and a speaker of the same name are one person in one meeting")
        check(stats.people.dropFirst().first?.meetings == 2, "spellings with and without diacritics are one person")
        let weekdays = stats.weekdayTotals(timeZone: utc.timeZone)
        check(weekdays.map(\.count) == [1, 2, 1, 0, 0, 0, 0] && weekdays.map(\.seconds) == [3600, 7200, 600, 0, 0, 0, 0]
              && weekdays.map(\.days) == [1, 2, 1, 0, 0, 0, 0] && MeetingStats.busiestWeekday(weekdays) == 1,
              "meetings, recorded time and meeting days per weekday, Monday first")
        let recent = stats.weekdayTotals(since: "2026-11-23", timeZone: utc.timeZone)
        check(recent[1].count == 1 && near(recent[1].seconds, 1800) && MeetingStats.busiestWeekday(recent) == 0,
              "the weekday card covers the days card's window only")
        let timeOverCount = MeetingStats.compute(from: [
            MeetingRecord(url: url("t1"), title: nil, start: at(30, 11, 9), duration: 3600, speaking: [:]),
            MeetingRecord(url: url("t2"), title: nil, start: at(3, 12, 9), duration: 300, speaking: [:]),
            MeetingRecord(url: url("t3"), title: nil, start: at(3, 12, 10), duration: 300, speaking: [:]),
            MeetingRecord(url: url("t4"), title: nil, start: at(26, 11, 11), duration: 300, speaking: [:])
        ], owner: "", now: at(4, 12, 12), calendar: utc).weekdayTotals(timeZone: utc.timeZone)
        check(timeOverCount[3].count == 3 && timeOverCount[3].days == 2 && MeetingStats.busiestWeekday(timeOverCount) == 0,
              "the busiest weekday has the most time, not the most meetings")
        var tie = Array(repeating: MeetingStats.Weekday(), count: 7)
        tie[2] = .init(count: 1, seconds: 600, days: 1)
        tie[4] = .init(count: 2, seconds: 600, days: 1)
        check(MeetingStats.busiestWeekday(tie) == 4, "equal time: more meetings win")
        tie[4].count = 1
        check(MeetingStats.busiestWeekday(tie) == 2, "equal everything: the earlier weekday wins")
        var prague = Calendar(identifier: .gregorian)
        prague.timeZone = TimeZone(identifier: "Europe/Prague")!
        let lateMonday = utc.date(from: DateComponents(year: 2026, month: 11, day: 30, hour: 23, minute: 30))!
        let night = MeetingStats.compute(from: [MeetingRecord(url: url("n"), title: nil, start: lateMonday, duration: 600, speaking: [:])],
                                         owner: "", now: at(4, 12, 12), calendar: prague)
        check(night.weekdayTotals(timeZone: prague.timeZone)[1].count == 1, "the weekday follows the time zone of the day keys")
        check(stats.busiestDay?.key == "2026-11-17", "the busiest day breaks a tie by recorded time")
        check(stats.longest?.url == url("c"), "the longest meeting")
        check(stats.series?.count == 2 && stats.series?.latest == url("b") && near(stats.series?.averageSeconds ?? 0, 2700),
              "the most frequent name ignores case; its newest meeting opens")
        check(MeetingStats.personKey("Bílý Roman") == MeetingStats.personKey("Roman Bily (Guest)"),
              "name order, diacritics and a guest suffix do not split a person")

        let empty = MeetingStats.compute(from: [], owner: "Jiří Novák")
        check(empty.count == 0 && empty.myShare == nil && empty.people.isEmpty && empty.series == nil
              && MeetingStats.busiestWeekday(empty.weekdayTotals()) == nil && empty.weekdayTotals().allSatisfy { $0.count == 0 },
              "no meetings give an empty overview")
        let quiet = MeetingStats.compute(from: [records[2]].map {
            MeetingRecord(url: $0.url, title: "Jednou", start: $0.start, duration: $0.duration, speaking: [:])
        }, owner: "")
        check(quiet.series == nil && quiet.myShare == nil, "a single meeting is no series; no speech, no share")

        // A test start of one line and no length is not a meeting: it changes no number.
        let stub = MeetingRecord(url: url("stub"), title: "Weekly CRM", start: at(2, 12, 9), duration: 0, speaking: ["Já": 0.4])
        let withStub = MeetingStats.compute(from: records + [stub], owner: "Jiří Novák", now: at(3, 12, 12), calendar: utc)
        check(withStub.count == 4 && near(withStub.averageSeconds, 2850) && withStub.weekdayTotals(timeZone: utc.timeZone) == weekdays
              && withStub.lastWeekCount == 2 && withStub.series?.count == 2,
              "a recording under a minute is left out of the count, the average, the weekdays and the series")
        check(MeetingStats.compute(from: [stub], owner: "").count == 0, "only stub recordings give the empty overview")

        // Week boundaries: exactly 7 days ago is still the last week, a start in the future is in neither week.
        let edge = MeetingStats.compute(from: [
            MeetingRecord(url: url("w1"), title: nil, start: at(26, 11, 12), duration: 600, speaking: [:]),
            MeetingRecord(url: url("w2"), title: nil, start: at(19, 11, 12), duration: 600, speaking: [:]),
            MeetingRecord(url: url("w3"), title: nil, start: at(3, 12, 13), duration: 600, speaking: [:])
        ], owner: "", now: at(3, 12, 12), calendar: utc)
        check(edge.count == 3 && edge.lastWeekCount == 1 && edge.previousWeekCount == 1,
              "7 days ago counts in the last week, 14 days ago in the week before, the future in neither")

        // The days card names the busiest day of its own window only.
        check(stats.busiestDay(since: "2026-11-23", timeZone: utc.timeZone)?.key == "2026-11-30"
              && stats.busiestDay(since: "2026-12-04") == nil, "the busiest day can be limited to the grid")
        // Day keys stay Gregorian under another system calendar, so they match the heatmap grid.
        var buddhist = Calendar(identifier: .buddhist)
        buddhist.timeZone = utc.timeZone
        let buddhistStats = MeetingStats.compute(from: records, owner: "Jiří Novák", now: at(3, 12, 12), calendar: buddhist)
        check(buddhistStats.dayCounts.keys.sorted() == stats.dayCounts.keys.sorted() && buddhistStats.weekdayTotals(timeZone: utc.timeZone) == weekdays,
              "day keys are Gregorian whatever the system calendar")

        check(MeetingInsightsPage.duration(5400) == "1 h 30 min" && MeetingInsightsPage.duration(2400) == "40 min"
              && MeetingInsightsPage.duration(7200) == "2 h" && MeetingInsightsPage.compactDuration(38 * 3600 + 1200) == "38 h",
              "meeting time reads as hours and minutes")
        let previous = UserDefaults.standard.string(forKey: "appLanguage")
        UserDefaults.standard.set("cs", forKey: "appLanguage")
        check(MeetingInsightsPage.barHours(720) == "0,2 h" && MeetingInsightsPage.barHours(30_600) == "8,5 h", "weekday bars in hours, Czech")
        check(MeetingInsightsPage.barHours(60) == "1 min" && MeetingInsightsPage.barHours(150) == "3 min" && MeetingInsightsPage.barHours(360) == "0,1 h",
              "a weekday with only a short meeting shows minutes, not 0,0 h")
        check(HeatCalendar.keyFormatter.calendar.identifier == .gregorian
              && HeatCalendar.keyFormatter.string(from: Date(timeIntervalSince1970: 1_796_342_400)).hasPrefix("2026-"),
              "the grid's day keys are Gregorian like the meeting days")
        check(MeetingInsightsPage.meetingCount(1) == "1 schůzka" && MeetingInsightsPage.meetingCount(3) == "3 schůzky"
              && MeetingInsightsPage.meetingCount(5) == "5 schůzek", "Czech plural of meetings")
        check(MeetingInsightsPage.pluralWord(1, "schůzka", "schůzky", "schůzek") == "schůzka"
              && MeetingInsightsPage.pluralWord(3, "schůzka", "schůzky", "schůzek") == "schůzky"
              && MeetingInsightsPage.pluralWord(63, "schůzka", "schůzky", "schůzek") == "schůzek", "the caption under the count agrees with it")
        UserDefaults.standard.set("en", forKey: "appLanguage")
        check(MeetingInsightsPage.pluralWord(1, "schůzka", "schůzky", "schůzek") == "meeting"
              && MeetingInsightsPage.pluralWord(3, "schůzka", "schůzky", "schůzek") == "meetings", "English caption under the count")
        check(MeetingInsightsPage.barHours(30_600) == "8.5 h", "weekday bars in hours, English")
        if let previous { UserDefaults.standard.set(previous, forKey: "appLanguage") }
        else { UserDefaults.standard.removeObject(forKey: "appLanguage") }

        // Loader: reads transcript and participants once, then reuses them while the files stay the same.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-stats-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let transcript = folder.appendingPathComponent("schuzka-2026-12-01_10-00 Weekly.md")
        try? md.write(to: transcript, atomically: true, encoding: .utf8)
        TeamsParticipants.save(["Roman Bílý", "Simona Horáková"], for: transcript)
        let input = [(url: transcript, start: at(1, 12, 10), title: Optional("Weekly"))]
        let first = MeetingStatsStore.load(input, cache: [:])
        check(first.records.first?.participants == ["Roman Bílý", "Simona Horáková"] && near(first.records.first?.duration ?? 0, 60.4),
              "the loader reads the transcript and its participants")
        let cached = MeetingStatsStore.Cached(modified: first.cache[transcript]!.modified,
                                              participantsModified: first.cache[transcript]!.participantsModified,
                                              digest: MeetingRecord.Digest(duration: 999, speaking: [:]), participants: [])
        let second = MeetingStatsStore.load(input, cache: [transcript: cached])
        check(second.records.first?.duration == 999, "an unchanged transcript is not read again")

        // A changed transcript (a speaker renamed) is read again.
        let later = (first.cache[transcript]!.modified).addingTimeInterval(60)
        try? FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: transcript.path)
        let third = MeetingStatsStore.load(input, cache: [transcript: cached])
        check(near(third.records.first?.duration ?? 0, 60.4), "a changed transcript is read again")
        // A participant list removed later drops the participants.
        try? FileManager.default.removeItem(at: TeamsParticipants.fileURL(for: transcript))
        let fourth = MeetingStatsStore.load(input, cache: third.cache)
        check(fourth.records.first?.participants == [], "a removed participant list is noticed")
        // Saved audio longer than the transcript (transcription stopped early) sets the length; the file is sparse.
        let audio = Notetaker.audioURL(for: transcript)
        FileManager.default.createFile(atPath: audio.path, contents: nil)
        if let handle = try? FileHandle(forWritingTo: audio) {
            try? handle.truncate(atOffset: 44 + 64_000 * 300)
            try? handle.close()
        }
        let fifth = MeetingStatsStore.load(input, cache: fourth.cache)
        check(near(fifth.records.first?.duration ?? 0, 300), "the saved audio's length wins over a shorter transcript")
        try? FileManager.default.removeItem(at: audio)
        check(near(MeetingStatsStore.load(input, cache: fifth.cache).records.first?.duration ?? 0, 60.4),
              "without audio the transcript gives the length")
    }
}

extension SelfTest {
    /// Crash-safe recording audio: the parts on disk give the same WAV as the samples in memory, and a recording cut
    /// short by a crash is saved at the next launch.
    static func recordingSpool() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-spool-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let mic: [Float] = (0..<40_000).map { sin(Float($0) * 0.05) * 0.8 }
        let system: [Float] = (0..<23_000).map { cos(Float($0) * 0.03) * 1.3 }   // clipped like the real writer

        // Stop: parts appended in uneven pieces become the WAV `AudioFile.write` makes.
        let reference = folder.appendingPathComponent("reference.wav")
        try? AudioFile.write(mic: mic, system: system, to: reference)
        let meeting = folder.appendingPathComponent("schuzka-2026-12-03_15-46.md")
        if let spool = try? RecordingSpool(transcript: meeting) {
            spool.append(mic: Array(mic[0..<17_000]), system: Array(system[0..<5_000]))
            spool.append(mic: Array(mic[17_000...]), system: [])
            spool.append(mic: [], system: Array(system[5_000...]))
            spool.close()
            check(spool.status.mic == mic.count && spool.status.system == system.count && spool.status.failure == nil,
                  "the spool counts every sample written")
            check(RecordingSpool.leftovers(in: folder) == [meeting], "an open recording leaves its parts next to the transcript")
            let frames = try? RecordingSpool.finalize(transcript: meeting)
            let made = try? Data(contentsOf: Notetaker.audioURL(for: meeting))
            check(frames == mic.count && made != nil && made == (try? Data(contentsOf: reference)),
                  "the WAV assembled from the parts is byte for byte the one written from memory")
            check(RecordingSpool.leftovers(in: folder).isEmpty, "the parts are removed once the WAV is there")
        } else {
            check(false, "the spool opens in a writable folder")
        }

        // Crash: the parts and the live transcript are left; the next launch makes the WAV and keeps the lines.
        let crashed = folder.appendingPathComponent("schuzka-2026-12-03_16-00 Porada.md")
        let live = "# Porada · 3. 12. 2026 16:00\n\n**Já** _00:01_: Dobrý den.\n\n"
        try? live.write(to: crashed, atomically: true, encoding: .utf8)
        if let spool = try? RecordingSpool(transcript: crashed) {
            spool.append(mic: mic, system: system)
            spool.close()
        }
        let start = Date(timeIntervalSince1970: 1_796_310_000)
        let outcome = try? RecordingSpool.recover(crashed, start: start)
        let text = (try? String(contentsOf: crashed, encoding: .utf8)) ?? ""
        let audio = try? AudioFile.read(from: Notetaker.audioURL(for: crashed))
        check(outcome == .assembled(mic.count) && audio?.mic.count == mic.count, "a recording cut short by a crash gets its WAV back")
        check(text.hasPrefix("# Porada · 3. 12. 2026 16:00\n\n**\(RecordingSpool.recoveredNote)**")
              && text.contains("**Já** _00:01_: Dobrý den."), "the recovered transcript keeps its lines and says it was recovered")
        check(AppModel.parse(text).count == 1, "the recovery note is no transcript line (no speaker comes from it)")
        check(RecordingSpool.leftovers(in: folder).isEmpty, "after the recovery no parts are left, so it runs once")
        check(RecordingSpool.recoveredTranscript(existing: text, title: nil, start: start) == text, "the note is added once")

        // Crash before the first transcript line was written: a transcript is made, and it is listed.
        let bare = folder.appendingPathComponent("schuzka-2026-12-03_16-10.md")
        if let spool = try? RecordingSpool(transcript: bare) {
            spool.append(mic: [0.1, 0.2], system: [])
            spool.close()
        }
        check((try? RecordingSpool.recover(bare, start: start)) == .assembled(2), "a short recording is recovered too")
        let made = (try? String(contentsOf: bare, encoding: .utf8)) ?? ""
        check(made.hasPrefix("# Schůzka · ") && made.contains(RecordingSpool.recoveredNote) && AppModel.hasTranscriptLines(bare),
              "a missing transcript is created with a heading and the note, and the meeting is listed")

        // The app died after the WAV was complete, before the parts were removed: the WAV stays as it is.
        let done = folder.appendingPathComponent("schuzka-2026-12-03_16-20.md")
        try? AudioFile.write(mic: mic, system: system, to: Notetaker.audioURL(for: done))
        if let spool = try? RecordingSpool(transcript: done) {
            spool.append(mic: [0.5], system: [0.5])
            spool.close()
        }
        check((try? RecordingSpool.recover(done, start: start)) == .alreadySaved
              && (try? AudioFile.read(from: Notetaker.audioURL(for: done)))?.mic.count == mic.count,
              "a complete WAV is kept and the leftover parts go")

        // Parts without audio: removed, nothing made.
        let empty = folder.appendingPathComponent("schuzka-2026-12-03_16-30.md")
        if let spool = try? RecordingSpool(transcript: empty) { spool.close() }
        check((try? RecordingSpool.recover(empty, start: start)) == .empty
              && !FileManager.default.fileExists(atPath: Notetaker.audioURL(for: empty).path)
              && RecordingSpool.leftovers(in: folder).isEmpty, "empty parts make no WAV and are removed")

        // A running recording (this or another Dictum process) holds its parts: the crash recovery leaves them alone.
        let running = folder.appendingPathComponent("schuzka-2026-12-03_16-40.md")
        if let spool = try? RecordingSpool(transcript: running) {
            spool.append(mic: [0.1, 0.2, 0.3], system: [0.1])
            _ = spool.status
            check(!RecordingSpool.leftovers(in: folder).contains(running), "the parts of a running recording are no leftovers")
            check((try? RecordingSpool.recover(running, start: start)) == .inUse
                  && FileManager.default.fileExists(atPath: RecordingSpool.partURLs(for: running).mic.path),
                  "recovering a running recording touches nothing")
            check((try? RecordingSpool(transcript: running)) == nil, "a second spool cannot open parts another one writes")
            spool.close()
            check(RecordingSpool.leftovers(in: folder).contains(running), "once closed (or crashed) the parts are leftovers again")
            _ = try? RecordingSpool.finalize(transcript: running)
        }

        // The WAV cannot be made (here: a read-only folder): the parts stay for the next launch, nothing half-made is left.
        let locked = folder.appendingPathComponent("readonly", isDirectory: true)
        try? FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        let stuck = locked.appendingPathComponent("schuzka-2026-12-03_16-50.md")
        if let spool = try? RecordingSpool(transcript: stuck) {
            spool.append(mic: mic, system: system)
            spool.close()
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        let failed = (try? RecordingSpool.finalize(transcript: stuck)) == nil
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        let stuckParts = RecordingSpool.partURLs(for: stuck)
        check(failed && FileManager.default.fileExists(atPath: stuckParts.mic.path) && FileManager.default.fileExists(atPath: stuckParts.system.path)
              && RecordingSpool.leftovers(in: locked) == [stuck]
              && !FileManager.default.fileExists(atPath: Notetaker.audioURL(for: stuck).path + ".tmp"),
              "a failed assembly keeps both parts and the meeting stays a leftover")
        check((try? RecordingSpool.recover(stuck, start: start)) == .assembled(mic.count), "the next try (folder writable again) saves it")

        // A WAV of another recording under the same name (two starts in one minute): the parts become a meeting of their own.
        let shared = folder.appendingPathComponent("schuzka-2026-12-03_17-00 Porada.md")
        try? AudioFile.write(mic: [0.5, 0.5], system: [], to: Notetaker.audioURL(for: shared))
        if let spool = try? RecordingSpool(transcript: shared) {
            spool.append(mic: mic, system: system)
            spool.close()
        }
        if case .assembledAs(let other, let frames)? = try? RecordingSpool.recover(shared, start: start) {
            check(frames == mic.count && other != shared && AppModel.startDate(of: other) != nil
                  && MeetingTitles.fileTitle(of: other) == "Porada"
                  && (try? AudioFile.read(from: Notetaker.audioURL(for: shared)))?.mic.count == 2
                  && (try? AudioFile.read(from: Notetaker.audioURL(for: other)))?.mic.count == mic.count,
                  "the shorter WAV of the first recording is kept and the parts get a name of their own (\(other.lastPathComponent))")
        } else {
            check(false, "a WAV shorter than the parts is not taken for the finished file")
        }

        // Names: a second start in the same minute gets seconds in its name, still read as the same start and title.
        let at = Date(timeIntervalSince1970: 1_796_310_000)
        let firstName = Notetaker.freeOutputURL(in: folder, startedAt: at, title: "Plán")
        try? Data().write(to: Notetaker.audioURL(for: firstName))
        let secondName = Notetaker.freeOutputURL(in: folder, startedAt: at, title: "Plán")
        check(secondName.lastPathComponent == firstName.lastPathComponent.replacingOccurrences(of: " Plán.md", with: "-00 Plán.md")
              && AppModel.startDate(of: secondName) == AppModel.startDate(of: firstName) && MeetingTitles.fileTitle(of: secondName) == "Plán",
              "a taken name (\(firstName.lastPathComponent)) gives \(secondName.lastPathComponent)")

        let flight = InFlight()
        check(flight.begin() && !flight.begin(), "a second live diarization waits while one still runs")
        flight.end()
        check(flight.begin(), "after it finished the next one may run")
    }

    /// The "[výkon]" line and the process figures behind it.
    static func performanceLine() {
        var counters = Perf.Counters()
        counters.liveAudio = 60
        counters.liveCompute = 30
        counters.liveUnits = 9
        counters.diarizeCalls = 4
        counters.diarizeSeconds = 12.5
        counters.diarizeTimeouts = 2
        let line = Perf.line(cpu: 152.4, interval: 60, resident: 410, footprint: 520, threads: 41, thermal: "normální",
                             load: "tlak=varování úspora=ne", activity: "nahrávání=ano", busyNow: true, counters: counters)
        check(line.contains("CPU 152 % za 60 s") && line.contains("footprint 520 MB") && line.contains("vlákna 41")
              && line.contains("RTF 0.50") && line.contains("diarizace 4× 12.5 s (nedokončeno 2"),
              "the performance line has CPU, memory, threads and the speed of each stage (\(line))")
        check(!line.contains("zpřesnění"), "a stage that did not run is left out")
        check(line.contains("tlak=varování úspora=ne") && !line.contains("práce během intervalu"),
              "the performance line has memory pressure and Low Power Mode")
        var earlier = Perf.Counters()
        earlier.busy = true
        earlier.voiceCalls = 3
        earlier.voiceSeconds = 4.5
        let idleLine = Perf.line(cpu: 12, interval: 60, resident: 300, footprint: 400, threads: 20, thermal: "normální",
                                 load: "", activity: "", busyNow: false, counters: earlier)
        check(idleLine.contains("práce během intervalu=ano") && idleLine.contains("hlas úseků 3× 4.5 s"),
              "a minute whose work ended before the tick says so, and voice checks are counted (\(idleLine))")
        _ = Perf.take()
        Perf.noteBusy()
        check(Perf.take().busy && !Perf.take().busy, "the busy mark lasts one interval")
        Perf.voiceChecked(seconds: 2)
        let voiced = Perf.take()
        check(voiced.voiceCalls == 1 && voiced.voiceSeconds == 2 && voiced.busy, "a voice check is counted and marks the interval busy")
        Perf.transcribed(.refine, audio: 10, compute: 5, timedOut: false)
        Perf.diarizationSkipped()
        let taken = Perf.take()
        check(taken.refineUnits == 1 && taken.diarizeSkipped == 1 && Perf.take() == Perf.Counters(), "counters are per interval")
        check(Perf.cpuSeconds() > 0 && Perf.footprintMegabytes() > 0 && Perf.threadCount() > 0,
              "CPU time, footprint and threads of the process can be read")
    }

    /// Timelines of a Teams call with checks every 5 s: when the automatic recording stops.
    static func callEndTimelines() {
        typealias Check = AppModel.CallCheck
        func timeline(until end: TimeInterval, _ state: (TimeInterval) -> (window: Bool, mic: Bool?)) -> [Check] {
            stride(from: 0, through: end, by: 5).map { at in
                let now = state(at)
                return Check(at: at, window: now.window, mic: now.mic)
            }
        }
        // Muted in the call: Teams keeps the microphone, the window stays. Never stops.
        check(AppModel.simulatedStop(timeline(until: 1_200) { _ in (true, true) }) == nil, "a muted user mid-call is never stopped")
        // Hang up, Teams shows its screen after the call with the meeting name: stops 15 s after the microphone went.
        check(AppModel.simulatedStop(timeline(until: 900) { at in (true, at < 600) }) == 645,
              "hang up with the post-call window still open stops after 45 s (the microphone is the only sign)")
        // The microphone gone for 20 s or 40 s while the call window stays (a headset reconnecting): no stop.
        check(AppModel.simulatedStop(timeline(until: 900) { at in (true, !(600..<620).contains(at)) }) == nil
              && AppModel.simulatedStop(timeline(until: 900) { at in (true, !(600..<640).contains(at)) }) == nil,
              "a 20 s or 40 s microphone gap with the call window open does not stop it")
        check(AppModel.autoStopVerdict(signal: .teamsEnded, endFor: 10, endChecks: 3, armed: true, keepAfterCall: false,
                                       absent: 0, quiet: 0, windowStays: true) == .keep
              && AppModel.autoStopVerdict(signal: .teamsEnded, endFor: 40, endChecks: 9, armed: true, keepAfterCall: false,
                                          absent: 0, quiet: 0, windowStays: true) == .warn(remaining: 5),
              "with the window open the countdown shows only in the last seconds")
        // Stopped while the post-call window stays: the next check must not record that window again.
        let title = "Weekly sync | Microsoft Teams"
        check(AppModel.callReaction(title: title, confirmed: true, hits: 1, dismissed: title, prompted: title, autoRecord: true) == .ignore
              && AppModel.callReaction(title: title, confirmed: true, hits: 1, dismissed: title, prompted: title, autoRecord: false) == .ignore,
              "the call window left after an automatic stop starts no recording and no prompt")
        check(AppModel.callReaction(title: title, confirmed: true, hits: 1, dismissed: nil, prompted: nil, autoRecord: true) == .start
              && AppModel.callReaction(title: title, confirmed: true, hits: 1, dismissed: nil, prompted: nil, autoRecord: false) == .offer
              && AppModel.callReaction(title: title, confirmed: true, hits: 1, dismissed: nil, prompted: title, autoRecord: false) == .show
              && AppModel.callReaction(title: "Zoom", confirmed: false, hits: 1, dismissed: nil, prompted: nil, autoRecord: true) == .wait,
              "a call seen again after its window was gone is recorded or offered as before")
        // Hang up and the window closes: 15 s.
        check(AppModel.simulatedStop(timeline(until: 900) { at in (at < 600, at < 600) }) == 615,
              "hang up with the window gone stops after 15 s (was 60 s)")
        // The window goes a little after the microphone: still 15 s from the microphone.
        check(AppModel.simulatedStop(timeline(until: 900) { at in (at < 610, at < 600) }) == 615,
              "the post-call window closed after a few seconds does not restart the wait")
        // The microphone drops for 10 s (device switch) and comes back: no stop.
        check(AppModel.simulatedStop(timeline(until: 900) { at in (true, !(600..<610).contains(at)) }) == nil,
              "a microphone flicker under 15 s does not stop it")
        check(AppModel.simulatedStop(timeline(until: 900) { at in (at < 600 || at >= 610, !(600..<610).contains(at)) }) == nil,
              "a 10 s window reload with the microphone off does not stop it")
        // Joined without computer audio: Teams never used the microphone, so its absence proves nothing.
        check(AppModel.simulatedStop(timeline(until: 900) { at in (at < 600, false) }) == nil,
              "a call without computer audio is not stopped by the fast rule")
        // A recording started by hand, not with the call (manual, a phone call next to the Mac): never by this rule.
        check(AppModel.simulatedStop(timeline(until: 900) { at in (true, at < 600) }, eligible: false) == nil,
              "a manual recording is not stopped by the call end rule")
        // The call seen under 30 s (a splash window) does not arm the rule.
        check(AppModel.simulatedStop(timeline(until: 300) { at in (at < 20, at < 20) }) == nil,
              "a call window seen for 20 s does not arm the fast stop")
        check(AppModel.endSignal(window: true, teamsCall: true, teamsRunning: true, fresh: true, mic: false, eligible: true,
                                 micSeen: true, micBeforeGone: true, endCount: 0) == .present,
              "a Teams that has just restarted is rejoining, not ending")
        check(AppModel.endSignal(window: true, teamsCall: true, teamsRunning: true, fresh: false, mic: nil, eligible: true,
                                 micSeen: true, micBeforeGone: true, endCount: 0) == .present,
              "without microphone information the open window keeps the recording")
    }

    /// Outlook free/busy statuses are never meeting names; meetings named by them are repaired.
    static func placeholderStatuses() {
        for status in ["Working elsewhere", "Pracuji jinde", "Out of office", "Mimo kancelář", "Free", "Volno", "Busy",
                       "Obsazeno", "Tentative", "Nezávazně", "Předběžně", " WORKING ELSEWHERE ", "nezavazne", "mimo kancelar"] {
            check(MeetingTitles.isPlaceholderTitle(status), "\"\(status)\" is a free/busy status, no name")
        }
        check(!MeetingTitles.isPlaceholderTitle("Busy Friday sync") && !MeetingTitles.isPlaceholderTitle("Monthly MySkoda campaign update"),
              "a real subject is a name")
        let now = Date()
        let status = CalendarEvent(id: "x", title: "Working elsewhere", start: now.addingTimeInterval(-3_600), end: now.addingTimeInterval(3_600),
                                   isOnline: false, joinURL: nil)
        check(MeetingTitles.calendarEvent(forRecordingAt: now, teamsTitle: nil, in: [status]) == nil,
              "a status event never names a recording")

        typealias Fix = MeetingTitles.PlaceholderFix
        check(MeetingTitles.placeholderFix(base: "schuzka-2026-12-03_14-02 Tentative", heading: "Tentative", original: nil)
              == Fix(heading: "Schůzka", restored: false, base: "schuzka-2026-12-03_14-02"),
              "a status name without a name before goes back to the time and gets a name from the summary")
        check(MeetingTitles.placeholderFix(base: "schuzka-2026-12-03_17-34 Working elsewhere", heading: "Working elsewhere",
                                           original: "Monthly MySkoda campaign update")
              == Fix(heading: "Monthly MySkoda campaign update", restored: true, base: "schuzka-2026-12-03_17-34 Monthly MySkoda campaign update"),
              "a status name gives way to the Teams name it replaced, in the heading and the file name")
        check(MeetingTitles.placeholderFix(base: "schuzka-2026-12-02_10-00", heading: "Busy", original: "Bílý, Roman")
              == Fix(heading: "Bílý, Roman", restored: true, base: nil), "only the heading changes when the file name has no status")
        check(MeetingTitles.placeholderFix(base: "schuzka-2026-12-03_14-02 Tentative", heading: "Kampaň Vánoce", original: nil)
              == Fix(heading: nil, restored: false, base: "schuzka-2026-12-03_14-02"), "a name the user typed stays, the file loses the status")
        typealias Origin = MeetingTitles.Origin
        let manual = Origin(source: .user, original: "Working elsewhere")
        check(MeetingTitles.isStatusTakenAsUserName(manual, heading: "Working elsewhere")
              && MeetingTitles.isStatusTakenAsUserName(manual, heading: " working ELSEWHERE"),
              "a status saved as the user's name by a manual start (same as its original) counts as a status")
        check(!MeetingTitles.isStatusTakenAsUserName(Origin(source: .user, original: "Bílý, Roman"), heading: "Volno")
              && !MeetingTitles.isStatusTakenAsUserName(Origin(source: .user, original: nil), heading: "Volno")
              && !MeetingTitles.isStatusTakenAsUserName(manual, heading: "Kampaň Vánoce")
              && !MeetingTitles.isStatusTakenAsUserName(Origin(source: .calendar, original: "Busy"), heading: "Busy")
              && !MeetingTitles.isStatusTakenAsUserName(nil, heading: "Busy"),
              "a status the user typed over another name, a renamed meeting and other origins stay as they are")
        check(MeetingTitles.placeholderFix(base: "schuzka-2026-12-03_17-34 Working elsewhere", heading: "Working elsewhere", original: nil)
              == Fix(heading: "Schůzka", restored: false, base: "schuzka-2026-12-03_17-34"),
              "the manual start named by a status goes back to the time and gets a name from the summary")
        check(MeetingTitles.placeholderFix(base: "schuzka-2026-12-03_11-50 Call with 404 Campaigns-chaos", heading: "Call with 404 Campaigns/chaos",
                                           original: nil) == nil, "a meeting with a real name is left alone")
        // The repair's own decision, with the exact origin file of the meeting that was skipped on 2026-12-03.
        let skipped = MeetingTitles.placeholderRepair(origin: manual, heading: "Working elsewhere",
                                                      base: "schuzka-2026-12-03_17-34 Working elsewhere")
        check(skipped?.fix == Fix(heading: "Schůzka", restored: false, base: "schuzka-2026-12-03_17-34")
              && skipped?.origin == Origin(source: .calendar, original: nil),
              "the repair renames the manual start named \"Working elsewhere\" and drops its user origin")
        check(MeetingTitles.placeholderRepair(origin: manual, heading: nil, base: "schuzka-2026-12-03_17-34 Working elsewhere")?.fix.base
              == "schuzka-2026-12-03_17-34", "without a heading the file name's status decides")
        check(MeetingTitles.placeholderRepair(origin: Origin(source: .user, original: "Bílý, Roman"), heading: "Volno",
                                              base: "schuzka-2026-12-03_09-00 Volno") == nil
              && MeetingTitles.placeholderRepair(origin: manual, heading: "Kampaň Vánoce",
                                                 base: "schuzka-2026-12-03_17-34 Working elsewhere") == nil,
              "the repair leaves a status the user typed and a meeting the user renamed")
        check(MeetingTitles.placeholderRepair(origin: Origin(source: .calendar, original: "Bílý, Roman"), heading: "Busy",
                                              base: "schuzka-2026-12-02_10-00")?.fix == Fix(heading: "Bílý, Roman", restored: true, base: nil),
              "a calendar status still gives way to the name before it")

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-rename-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let base = "schuzka-2026-12-03_14-02 Tentative"
        for suffix in [".md", ".wav", ".summary.txt", ".md.bak", ".title.json"] {
            try? Data("x".utf8).write(to: folder.appendingPathComponent(base + suffix))
        }
        try? Data("y".utf8).write(to: folder.appendingPathComponent("schuzka-2026-12-03_14-02 Tentative plan.md"))
        let moved = AppModel.renameMeetingFiles(of: folder.appendingPathComponent(base + ".md"), to: "schuzka-2026-12-03_14-02")
        let names = Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
        check(moved?.lastPathComponent == "schuzka-2026-12-03_14-02.md"
              && names.isSuperset(of: ["schuzka-2026-12-03_14-02.wav", "schuzka-2026-12-03_14-02.summary.txt",
                                       "schuzka-2026-12-03_14-02.md.bak", "schuzka-2026-12-03_14-02.title.json"])
              && !names.contains(where: { $0.hasPrefix(base + ".") })
              && names.contains("schuzka-2026-12-03_14-02 Tentative plan.md"),
              "all files of the meeting are renamed, another meeting with a similar name is not")
        try? Data("z".utf8).write(to: folder.appendingPathComponent("schuzka-2026-12-03_15-00 Busy.md"))
        try? Data("z".utf8).write(to: folder.appendingPathComponent("schuzka-2026-12-03_15-00.md"))
        check(AppModel.renameMeetingFiles(of: folder.appendingPathComponent("schuzka-2026-12-03_15-00 Busy.md"), to: "schuzka-2026-12-03_15-00") == nil,
              "a file name already taken is not overwritten")
        // Only the WAV name is taken: nothing moves, so the meeting is never split between two names.
        for suffix in [".md", ".wav", ".speakers.json"] {
            try? Data("a".utf8).write(to: folder.appendingPathComponent("schuzka-2026-12-03_16-00 Free" + suffix))
        }
        try? Data("b".utf8).write(to: folder.appendingPathComponent("schuzka-2026-12-03_16-00.wav"))
        let split = AppModel.renameMeetingFiles(of: folder.appendingPathComponent("schuzka-2026-12-03_16-00 Free.md"), to: "schuzka-2026-12-03_16-00")
        let after = Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
        check(split == nil && after.isSuperset(of: ["schuzka-2026-12-03_16-00 Free.md", "schuzka-2026-12-03_16-00 Free.wav",
                                                     "schuzka-2026-12-03_16-00 Free.speakers.json"])
              && !after.contains("schuzka-2026-12-03_16-00.md"),
              "a rename with any target name taken moves no file at all")
    }

    /// Live level bars of a recording: samples -> level -> bar heights, silence -> the idle shimmer.
    static func levelBars() {
        let silence = [Float](repeating: 0, count: 1_600)
        let hum = [Float](repeating: 0.002, count: 1_600) // −54 dB: room noise under the floor
        let speech = (0..<1_600).map { Float(sin(Double($0) * 0.2)) * 0.1 } // RMS 0.071, −23 dB
        let shout = (0..<1_600).map { Float(sin(Double($0) * 0.2)) * 0.9 }
        check(LevelMeter.rms([]) == 0 && LevelMeter.level(of: []) == 0 && LevelMeter.level(of: silence) == 0,
              "no samples and digital silence give level 0")
        check(near(Double(LevelMeter.rms(speech)), 0.1 / 2.0.squareRoot(), 0.002), "rms of a sine is amplitude / √2")
        check(LevelMeter.level(of: hum) < LevelMeter.silence, "room noise under −50 dB counts as silence")
        let speaking = LevelMeter.level(of: speech)
        check(speaking > 0.6 && speaking < 0.9, "normal speech fills most of a bar (\(speaking))")
        check(LevelMeter.level(of: shout) == 1, "loud sound is capped at a full bar")
        check(LevelMeter.normalized(rms: .nan) == 0 && LevelMeter.normalized(rms: -1) == 0, "a broken value draws as silence")
        check(LevelMeter.current(level: 0.8, at: 100, now: 100.2) == 0.8 && LevelMeter.current(level: 0.8, at: 100, now: 101) == 0,
              "a source that stopped delivering drops to silence instead of freezing high")
        // Silence: every bar in the low idle band, and it moves over time (shimmer) unless Reduce Motion.
        let idleA = LevelMeter.barHeights(history: [0, 0, 0], count: 20, time: 1, animated: true)
        let idleB = LevelMeter.barHeights(history: [0, 0, 0], count: 20, time: 1.3, animated: true)
        check(idleA.allSatisfy { $0 >= LevelMeter.idleHeight && $0 <= LevelMeter.idleHeight + LevelMeter.idleShimmer + 0.001 }, "silence shows only the low shimmer")
        check(idleA != idleB, "the idle shimmer moves")
        let still = LevelMeter.barHeights(history: [0], count: 20, time: 1, animated: false)
        check(still.allSatisfy { $0 == LevelMeter.idleHeight }
              && still == LevelMeter.barHeights(history: [0], count: 20, time: 7, animated: false),
              "with Reduce Motion the silent bars stand still")
        // Speech: the newest level in the middle, higher than the idle row, lower towards the ends.
        let loud = LevelMeter.barHeights(history: [0.9, 0.9, 0.9, 0.9, 0.9, 0.9, 0.9, 0.9, 0.9, 0.9, 0.9],
                                         count: 20, time: 1, animated: false)
        check(loud[9] > 0.85 && loud[0] < loud[9] && loud[19] < loud[10] && loud.allSatisfy { $0 <= 1 },
              "a loud level fills the middle bars and tapers to the ends")
        check(LevelMeter.age(index: 9, count: 20) == 0 && LevelMeter.age(index: 10, count: 20) == 0
              && LevelMeter.age(index: 0, count: 20) == 9 && LevelMeter.age(index: 2, count: 5) == 0,
              "the newest level is in the middle, older ones towards the ends")
        let ripple = LevelMeter.barHeights(history: [0.9, 0, 0], count: 5, time: 1, animated: false)
        check(ripple[2] > 0.5 && ripple[0] == LevelMeter.idleHeight && ripple[4] == LevelMeter.idleHeight,
              "a new sound shows in the middle first")
        // Drawn size: a short row rests on upright pills (not "•••"), a long one on round dots; full fills the area.
        let restSmall = LevelMeter.drawnHeight(LevelMeter.idleHeight, barWidth: 3, area: 16, idleAspect: 2.2)
        let restLong = LevelMeter.drawnHeight(LevelMeter.idleHeight, barWidth: 6, area: 26, idleAspect: 1)
        let shimmer = LevelMeter.drawnHeight(LevelMeter.idleHeight + LevelMeter.idleShimmer, barWidth: 3, area: 16,
                                             idleAspect: 2.2)
        check(abs(restSmall - 6.6) < 0.01 && abs(restLong - 6) < 0.01 && shimmer > restSmall + 1
              && LevelMeter.drawnHeight(1, barWidth: 3, area: 16, idleAspect: 2.2) == 16
              && LevelMeter.drawnHeight(0, barWidth: 10, area: 8, idleAspect: 2.2) == 8,
              "idle bars keep their resting shape and the shimmer shows above it; a full bar fills the row")
        // Smoothing: a fast rise, a slower fall, and it settles.
        let up = LevelMeter.smooth(0, toward: 1), down = LevelMeter.smooth(1, toward: 0)
        check(up > 0.5 && down > 0.5 && down < 1, "the level rises fast and falls slowly")
        let history = LevelHistory(depth: 3)
        history.tick(at: 10, level: 1, interval: 1.0 / 15)
        history.tick(at: 10.01, level: 1, interval: 1.0 / 15) // within the same frame: ignored
        let first = history.level(age: 0)
        history.tick(at: 10.07, level: 1, interval: 1.0 / 15)
        check(first > 0 && history.level(age: 1) == first && history.level(age: 0) > first && history.level(age: 2) == 0,
              "the history keeps one value per frame, newest first")
        check(history.level(age: 5) == 0 && history.level(age: -1) == 0, "ages outside the history are silent")
    }

    /// "Dnes v kalendáři" lists meetings only: no free/busy statuses, no all-day events; the recording's source line.
    static func calendarAgenda() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Prague")!
        let day = calendar.date(from: DateComponents(year: 2026, month: 12, day: 4))!
        func event(_ title: String, _ from: Double, _ hours: Double) -> CalendarEvent {
            let start = day.addingTimeInterval(from * 3_600)
            return CalendarEvent(id: title, title: title, start: start, end: start.addingTimeInterval(hours * 3_600),
                                 isOnline: false, joinURL: nil)
        }
        let events = [event("Working elsewhere", 9, 8), event("Plánování Q1", 10, 1), event("Tentative", 13, 1),
                      event("Stand-up e-shop", 0, 0.5), event("Obsazeno", 15, 1), event("Celodenní workshop", 0, 24)]
        let agenda = MeetingTitles.agenda(events).map(\.title)
        check(agenda == ["Plánování Q1", "Stand-up e-shop", "Celodenní workshop"],
              "today's calendar hides free/busy statuses, keeps meetings at midnight and long ones (\(agenda))")
        check(MeetingTitles.agenda([]).isEmpty, "no events, an empty agenda")
        // Graph: an all-day event is floating midnight ("2026-12-04T00:00:00", read as UTC = 01:00 in Prague), so only
        // its isAllDay flag tells it apart; it and a cancelled meeting are dropped, a timed meeting is kept.
        let graph = """
        {"value":[
         {"id":"a","subject":"Státní svátek","start":{"dateTime":"2026-12-04T00:00:00.0000000"},
          "end":{"dateTime":"2026-12-05T00:00:00.0000000"},"isAllDay":true},
         {"id":"b","subject":"Plánování Q1","start":{"dateTime":"2026-12-04T09:00:00.0000000"},
          "end":{"dateTime":"2026-12-04T10:00:00.0000000"},"isAllDay":false,"isOnlineMeeting":true},
         {"id":"c","subject":"Zrušeno","start":{"dateTime":"2026-12-04T11:00:00.0000000"},
          "end":{"dateTime":"2026-12-04T12:00:00.0000000"},"isCancelled":true},
         {"id":"d","subject":"Revize","start":{"dateTime":"2026-12-04T13:00:00.0000000"},
          "end":{"dateTime":"2026-12-04T13:30:00.0000000"}}
        ]}
        """
        let parsed = (try? MicrosoftCalendar.events(fromGraph: Data(graph.utf8)))?.map(\.title)
        check(parsed == ["Plánování Q1", "Revize"], "Graph drops all-day (by its flag) and cancelled events (\(parsed ?? []))")
        check(MeetingTitles.recordingSource(teams: true, otherSide: true) == L10n.f("Teams · %@", L10n.t("Já + druhá strana"))
              && MeetingTitles.recordingSource(teams: false, otherSide: false) == L10n.t("Mikrofon")
              && MeetingTitles.recordingSource(teams: true, otherSide: false) == L10n.f("Teams · %@", L10n.t("Mikrofon")),
              "the recording card says what it hears")
    }

    /// The recording counter and the launcher's dictation label.
    static func recordingCounter() {
        check(RecordingClock.format(0) == "00:00" && RecordingClock.format(59) == "00:59" && RecordingClock.format(754) == "12:34"
              && RecordingClock.format(2_754) == "45:54", "the counter shows mm:ss under an hour")
        check(RecordingClock.format(3_600) == "1:00:00" && RecordingClock.format(3_725) == "1:02:05", "from an hour it shows h:mm:ss")
        check(RecordingClock.format(-5) == "00:00", "a clock moved back shows zero")
        let rightOption = DictationKey(keyCode: 61, modifiers: 0, keyName: nil)
        let label = LauncherView.dictateLabel([ShortcutBinding(action: .pushToTalk, key: rightOption)])
        check(label == L10n.f("Diktovat %@", rightOption.label) && !label.contains("fn"),
              "the launcher names the dictation key set in Settings (\(label)), not fn")
        check(LauncherView.dictateLabel([]) == L10n.t("Diktovat"), "without a dictation key the launcher says just Diktovat")
        let echo = Notetaker.echoFlags([(isMe: false, time: 10, text: "Pošleme newsletter zítra ráno všem"),
                                        (isMe: true, time: 12, text: "pošleme newsletter zítra ráno"),
                                        (isMe: true, time: 40, text: "pošleme newsletter zítra ráno")])
        check(echo == [true, false, true], "a microphone line repeating the other side at the same moment is echo, later it is not")
    }

    /// Picking a person for a speaker's name (the list under the field) and giving one line to another speaker.
    static func speakerPickAndMove() {
        let built = SpeakerSuggestions.build(current: "Osoba 2",
                                             speakers: ["Roman Bílý", "Já", "Osoba 2", "Osoba 3", "Já", "Roman Bílý"],
                                             participants: ["Roman Bily", "Simona Horáková", "Jiří Tester"],
                                             voices: ["Jan Šebek", "Simona Horáková"], owner: "Jiří Tester")
        check(built.map(\.name) == ["Já", "Roman Bílý", "Osoba 3", "Simona Horáková", "Jan Šebek"],
              "speaker list: Já first, the other speakers as they spoke, then participants and voices, each once, not the label itself or the user")
        check(built.prefix(3).allSatisfy { $0.kind == .speaker } && built[3].kind == .participant && built[4].kind == .voice,
              "speaker list: speakers of the meeting are merges, the rest are names")
        let filtered = SpeakerSuggestions.filter(built, query: "sim hor")
        check(filtered.map(\.name) == ["Simona Horáková"], "speaker list: typed words match word starts without diacritics")
        check(SpeakerSuggestions.filter(built, query: "ja").map(\.name) == ["Já", "Jan Šebek"]
              && SpeakerSuggestions.filter(built, query: "sebek").map(\.name) == ["Jan Šebek"],
              "speaker list: \"ja\" finds Já and Jan, \"sebek\" finds Šebek")
        check(SpeakerSuggestions.filter(built, query: "").count == built.count
              && SpeakerSuggestions.filter(built, query: "Osoba 2", current: "Osoba 2").count == built.count,
              "speaker list: an empty field or the unchanged label shows everyone")
        check(SpeakerSuggestions.filter(built, query: "Petra Malá").isEmpty, "speaker list: a new name matches nobody, Enter keeps it")

        let transcript = """
        # Plánování Q1 – 3. 12. 2026 10:00

        **Já** _00:01_: Dobrý den všem.

        **Roman Bílý** _00:05_: Ahoj, můžeme začít.

        **Osoba 2** _00:09_: Já mám připravené čísla.

        **Osoba 2** _00:14_: Pošlu je po schůzce.

        **Simona Horáková** _01:02_: Díky, to stačí.
        """
        let entries = AppModel.parse(transcript)
        let line = entries[3]
        let moved = AppModel.movedLine(in: transcript, index: 3, speaker: line.speaker, time: line.time, text: line.text, to: "Roman Bílý")
        let after = moved.map(AppModel.parse) ?? []
        check(after.count == entries.count && after[3].speaker == "Roman Bílý" && after[3].time == "00:14"
              && after[3].text == "Pošlu je po schůzce.",
              "move line: line 3 goes to the other speaker with its time and text")
        check(zip(entries, after).enumerated().allSatisfy { $0.offset == 3 || ($0.element.0.speaker == $0.element.1.speaker
                                                                                  && $0.element.0.time == $0.element.1.time
                                                                                  && $0.element.0.text == $0.element.1.text) }
              && moved?.hasPrefix("# Plánování Q1 – 3. 12. 2026 10:00\n\n**Já**") == true
              && moved?.components(separatedBy: "\n").count == transcript.components(separatedBy: "\n").count,
              "move line: the heading, blank lines and every other line stay")
        check(AppModel.movedLine(in: transcript, index: 3, speaker: "Osoba 3", time: line.time, text: line.text, to: "Já") == nil
              && AppModel.movedLine(in: transcript, index: 9, speaker: line.speaker, time: line.time, text: line.text, to: "Já") == nil,
              "move line: a line that changed meanwhile or is gone is not touched")
        check(AppModel.newSpeakerLabel(existing: ["Já", "Osoba 2", "Osoba 11", "Host 3", "Osoba"]) == "Osoba 12"
              && AppModel.newSpeakerLabel(existing: ["Já", "Roman Bílý"]) == "Osoba 1",
              "move line: a new speaker gets an Osoba number nobody uses")
        check(AppModel.orderedSpeakers(entries) == ["Já", "Roman Bílý", "Osoba 2", "Simona Horáková"],
              "move line: the menu lists each speaker once, as they first spoke")
    }
    /// Cutting one transcript line where someone else spoke inside it (`LineSplit`).
    static func lineSplitting() {
        let line = "Když prezident mluví, Dobrý den Václave. -Dobrý den. Když prezident jmenuje vládu, tak to platí."
        let transcript = """
        # Rozhovor – 4. 12. 2026 09:00

        **Já** _00:01_: Začneme.

        **Tomáš Krejčí** _00:10_: \(line)

        **Já** _00:30_: Díky.
        """
        func range(_ part: String, in text: String = line) -> NSRange { (text as NSString).range(of: part) }
        let middle = LineSplit.split(transcript: transcript, index: 1, speaker: "Tomáš Krejčí", time: "00:10",
                                     text: line, selection: (line as NSString).range(of: "Dobrý den", options: .backwards),
                                     to: "Jan Šebek")
        let parsed = middle.map { AppModel.parse($0.transcript) } ?? []
        // Characters before the answer "Dobrý den." (the user marked it without its dash and full stop).
        let answer = line.distance(from: line.startIndex, to: line.range(of: "Dobrý den", options: .backwards)!.lowerBound)
        check(parsed.map(\.speaker) == ["Já", "Tomáš Krejčí", "Jan Šebek", "Tomáš Krejčí", "Já"]
              && parsed[1].text == "Když prezident mluví, Dobrý den Václave."
              && parsed[2].text == "Dobrý den."
              && parsed[3].text == "Když prezident jmenuje vládu, tak to platí."
              && middle?.lineIndex == 2,
              "split line: a sentence in the middle goes to the other speaker, the text around it stays")
        check(parsed.count == 5 && parsed[1].time == "00:10"
              && MeetingMerge.seconds(fromClock: parsed[1].time) <= MeetingMerge.seconds(fromClock: parsed[2].time)
              && MeetingMerge.seconds(fromClock: parsed[2].time) <= MeetingMerge.seconds(fromClock: parsed[3].time)
              && MeetingMerge.seconds(fromClock: parsed[3].time) < 30
              && parsed[2].time == MeetingMerge.clock(10 + 20 * Double(answer) / Double(line.count)),
              "split line: the first part keeps its time, later ones are placed by their share up to the next line")
        check(middle?.transcript.contains("**Tomáš Krejčí** _00:10_: Když prezident mluví, Dobrý den Václave.\n\n**Jan Šebek**") == true
              && middle?.transcript.hasPrefix("# Rozhovor – 4. 12. 2026 09:00\n\n**Já** _00:01_: Začneme.\n\n") == true
              && middle?.transcript.hasSuffix("\n\n**Já** _00:30_: Díky.") == true,
              "split line: the parts are lines of their own with blank lines, the rest of the file stays")

        let start = LineSplit.split(transcript: transcript, index: 1, speaker: "Tomáš Krejčí", time: "00:10", text: line,
                                    selection: range("Když prezident mluví,"), to: "Já").map { AppModel.parse($0.transcript) } ?? []
        check(start.count == 4 && start[1].speaker == "Já" && start[1].time == "00:10" && start[1].text == "Když prezident mluví,"
              && start[2].speaker == "Tomáš Krejčí" && start[2].text.hasPrefix("Dobrý den Václave."),
              "split line: a mark at the start makes two lines, the first one with the original time")
        let end = LineSplit.split(transcript: transcript, index: 1, speaker: "Tomáš Krejčí", time: "00:10", text: line,
                                  selection: range("tak to platí"), to: "Osoba 3")
        let endParsed = end.map { AppModel.parse($0.transcript) } ?? []
        check(endParsed.count == 4 && endParsed[2].speaker == "Osoba 3" && endParsed[2].text == "tak to platí."
              && endParsed[1].text.hasSuffix("jmenuje vládu,") && end?.lineIndex == 2,
              "split line: a mark at the end takes its full stop along")
        let whole = LineSplit.split(transcript: transcript, index: 1, speaker: "Tomáš Krejčí", time: "00:10", text: line,
                                    selection: NSRange(location: 0, length: (line as NSString).length), to: "Já")
        check(whole?.transcript == AppModel.movedLine(in: transcript, index: 1, speaker: "Tomáš Krejčí", time: "00:10",
                                                      text: line, to: "Já") && whole?.lineIndex == 1,
              "split line: the whole line marked is the same as moving it")
        check(LineSplit.parts(of: "Václave. -Dobrý den.", selection: range("Dobrý", in: "Václave. -Dobrý den."))
              == [LineSplit.Part(text: "Václave.", offset: 0, selected: false),
                  LineSplit.Part(text: "Dobrý", offset: 10, selected: true),
                  LineSplit.Part(text: "den.", offset: 15, selected: false)]
              && LineSplit.parts(of: "Ano. -Dobrý den.", selection: range("-Dobrý den.", in: "Ano. -Dobrý den."))?[1].text == "Dobrý den."
              && LineSplit.parts(of: "Ano, prezident jmenuje.", selection: range("ezid", in: "Ano, prezident jmenuje."))?[1].text == "prezident",
              "split line: speaker dashes and spaces are trimmed, a mark inside a word takes the whole word")
        check(LineSplit.parts(of: line, selection: range(". -")) == nil
              && LineSplit.parts(of: line, selection: NSRange(location: 0, length: 0)) == nil
              && LineSplit.parts(of: "Ahoj", selection: NSRange(location: 2, length: 9)) == nil,
              "split line: a mark with no word or out of the text is refused")

        let times = LineSplit.times(start: 10, next: 12, text: "a b c d e f g h", offsets: [0, 4, 4, 12])
        let lastLine = LineSplit.times(start: 30, next: nil, text: "jedna dva tři čtyři pět", offsets: [0, 10, 20])
        let backwards = LineSplit.times(start: 30, next: 20, text: "jedna dva tři čtyři pět", offsets: [0, 10])
        check(times == times.sorted() && times.first == 10 && (times.last ?? 99) < 12
              && near(lastLine[1], 30.8) && near(lastLine[2], 31.6) && near(backwards[1], 30.8),
              "split line: estimated times never go back, 0.4 s per word on the last line or a next line not later")
        let late = LineSplit.split(transcript: "**Osoba 1** _101:59_: Raz dva tři čtyři pět. Šest.", index: 0, speaker: "Osoba 1",
                                   time: "101:59", text: "Raz dva tři čtyři pět. Šest.", selection: range("Šest.", in: "Raz dva tři čtyři pět. Šest."),
                                   to: "Já").map { AppModel.parse($0.transcript) } ?? []
        check(late.map(\.time) == ["101:59", "102:01"], "split line: times keep the mm:ss stamps over 99 minutes")

        check(LineSplit.split(transcript: transcript, index: 1, speaker: "Tomáš Krejčí", time: "00:10", text: "Jiný text.",
                              selection: NSRange(location: 0, length: 4), to: "Já") == nil
              && LineSplit.split(transcript: transcript, index: 7, speaker: "Tomáš Krejčí", time: "00:10", text: line,
                                 selection: range("Dobrý"), to: "Já") == nil
              && LineSplit.split(transcript: transcript, index: 1, speaker: "Tomáš Krejčí", time: "00:10", text: line,
                                 selection: range("Dobrý"), to: "Tomáš Krejčí") == nil,
              "split line: a line that changed meanwhile, is gone or the same speaker is not touched")

        let caret = LineSplit.offer(NSRange(location: (line as NSString).range(of: "Když prezident jmenuje").location, length: 0), in: line)
        check(caret?.isSelection == false && caret.map { (line as NSString).substring(with: $0.range) } == "Když prezident jmenuje vládu, tak to platí."
              && LineSplit.offer(NSRange(location: 0, length: 0), in: line) == nil
              && LineSplit.offer(NSRange(location: (line as NSString).length, length: 0), in: line) == nil
              && LineSplit.offer(range("Dobrý den Václave."), in: line)?.isSelection == true
              && LineSplit.offer(range(". -"), in: line) == nil,
              "split line: the menu offers a mark, or the rest of the line from a caret inside it")

        // A drag from just after "Václave": the full stop stays with that sentence, the dash goes.
        let short = "Dobrý den Václave. -Dobrý den. Když prezident řekl"
        check(LineSplit.parts(of: short, selection: range(". -Dobrý den", in: short)).map { $0.map(\.text) }
              == ["Dobrý den Václave.", "Dobrý den.", "Když prezident řekl"]
              && LineSplit.parts(of: short, selection: range(". -Dobrý den", in: short))?[1].selected == true,
              "split line: a mark starting on the punctuation before it leaves that punctuation where it was")
        let caretAfter = LineSplit.offer(NSRange(location: range(". -Dobrý", in: short).location, length: 0), in: short)
        check(caretAfter.flatMap { LineSplit.parts(of: short, selection: $0.range) }.map { $0.map(\.text) }
              == ["Dobrý den Václave.", "Dobrý den. Když prezident řekl"],
              "split line: a caret right before a full stop splits after it")

        // Decomposed accents (NFD): a range cutting "y" from its accent takes the whole character.
        let nfd = "Ahoj. Dobry\u{0301} den. Konec"
        let cut = LineSplit.parts(of: nfd, selection: NSRange(location: 6, length: 5))
        check(cut.map { $0.map(\.text) } == ["Ahoj.", "Dobry\u{0301}", "den. Konec"]
              && cut?.contains(where: { $0.text.unicodeScalars.first.map { $0.properties.isGraphemeExtend } == true }) == false
              && LineSplit.offer(NSRange(location: 11, length: 0), in: nfd).map { $0.range.location } == 10,
              "split line: a range or caret inside a character never leaves a lone accent")

        // Undo: the parts go back to one line, also after the split-off speaker (or the original one) was renamed.
        if let split = middle {
            let restored = LineSplit.unsplit(transcript: split.transcript, index: 1, written: split.written,
                                             speaker: "Tomáš Krejčí", time: "00:10", text: line)
            let renamed = split.transcript.replacingOccurrences(of: "**Jan Šebek**", with: "**Václav Novák**")
            let ownerRenamed = split.transcript.replacingOccurrences(of: "**Tomáš Krejčí**", with: "**Martin Veselý**")
            let edited = split.transcript.replacingOccurrences(of: ": Dobrý den.\n", with: ": Dobrý den, pane.\n")
            check(restored == transcript
                  && LineSplit.unsplit(transcript: renamed, index: 1, written: split.written, speaker: "Tomáš Krejčí",
                                       time: "00:10", text: line) == transcript
                  && LineSplit.unsplit(transcript: ownerRenamed, index: 1, written: split.written, speaker: "Tomáš Krejčí",
                                       time: "00:10", text: line)
                     == transcript.replacingOccurrences(of: "**Tomáš Krejčí**", with: "**Martin Veselý**"),
                  "split line: undo puts the line back, whoever was named since")
            check(LineSplit.unsplit(transcript: edited, index: 1, written: split.written, speaker: "Tomáš Krejčí",
                                    time: "00:10", text: line) == nil
                  && LineSplit.unsplit(transcript: split.transcript, index: 0, written: split.written, speaker: "Tomáš Krejčí",
                                       time: "00:10", text: line) == nil
                  && LineSplit.unsplit(transcript: transcript, index: 1, written: split.written, speaker: "Tomáš Krejčí",
                                       time: "00:10", text: line) == nil,
                  "split line: undo is refused once a part was edited or the parts are not there")
        } else {
            check(false, "split line: undo puts the line back, whoever was named since")
        }
        if let wholeSplit = whole {
            check(LineSplit.unsplit(transcript: wholeSplit.transcript, index: 1, written: wholeSplit.written,
                                    speaker: "Tomáš Krejčí", time: "00:10", text: line) == transcript,
                  "split line: undo of a whole line marked moves it back")
        }
    }
}

extension SelfTest {
    /// 1:1 Teams calls: the call window's title is the other person, every remote voice is that person unless it is
    /// clearly another saved person, and a new voice is saved only when it is clear.
    static func oneToOneCalls() {
        // Titles: a person, or a meeting.
        check(TeamsCall.personTitle("Petra Malá") == "Petra Malá", "a call window named after a person is that person")
        check(TeamsCall.personTitle("Krejčí, Tomáš", known: ["Tomáš Krejčí"]) == "Tomáš Krejčí", "Surname, Firstname is turned around")
        check(TeamsCall.personTitle("Krejčí, Tomáš (AB1)") == "Tomáš Krejčí",
              "Surname, Firstname with the organisation code of this tenant (a digit in the bracket)")
        check(TeamsCall.filterNames(["Roman Bílý", "Tomáš Krejčí"], me: "Roman Bílý", meeting: "Krejčí, Tomáš (AB1)") == ["Tomáš Krejčí"]
              && TeamsCall.filterNames(["Tomáš Krejčí"], me: nil, meeting: "Krejčí, Tomáš") == ["Tomáš Krejčí"],
              "the sole participant of a 1:1 call with a colleague is kept")
        check(TeamsCall.personTitle("Simona Horáková-Bílá") == "Simona Horáková-Bílá" && TeamsCall.personTitle("Petra O'Neill") == "Petra O'Neill"
              && TeamsCall.personTitle("FoD Teasery") == nil, "a double surname is a name, a mixed-case acronym is not")
        check(TeamsCall.personTitle("Roman, Simona", known: ["Roman Bílý", "Simona Horáková"]) == nil
              && TeamsCall.personTitle("Roman, Simona") == nil && TeamsCall.personTitle("Krejčí, Tomáš") == nil,
              "a group chat named after first names is no person (the comma form needs the bracket or a known person)")
        check(TeamsCall.personTitle("Jan ŠEBEK") == "Jan ŠEBEK", "a surname in capitals is still a name")
        check(TeamsCall.personTitle("Jan ŠEBEK (External unfamiliar)") == "Jan ŠEBEK", "a person from another organisation")
        check(TeamsCall.personTitle("Petra Malá | Acme Group | petra@example.com") == "Petra Malá", "organisation and e-mail are dropped")
        check(TeamsCall.personTitle("Simona Horakova", known: ["Simona Horáková"]) == "Simona Horáková", "a known spelling wins")
        let meetings = ["Meeting in Campaigns", "Call with 404 Campaigns-chaos", "404 Campaigns/chaos", "Marketing team meeting",
                        "One.CRM - Marketing - weekly meeting", "Final příprava před Governance", "FoD Teasery",
                        "Bílý, Roman, Jan Šebek, Horakova, Simona", "Wednesday Nov", "Sync", "Weekly Sync", "Town Hall",
                        "Revize Newsletteru – Roman Bílý", "Roman Bílý, Jan Šebek", "Q4 Plan", "Schůzka Týmu",
                        "EV ROADSHOW", "SKODA AUTO", "Nový Rok (2027)", "Kampaň Jaro (2/3)"]
        let accepted = meetings.filter { TeamsCall.personTitle($0) != nil }
        check(accepted.isEmpty, "meeting subjects, groups and dates are no person \(accepted)")
        check(TeamsCall.personTitle("Roman Bílý", calendarSubjects: ["Roman Bílý"]) == nil,
              "a title equal to a running calendar event is a scheduled meeting")

        // The participants keep the only other person even though the call is named after them.
        check(TeamsCall.filterNames(["Roman Bílý", "Petra Malá"], me: "Roman Bílý", meeting: "Petra Malá") == ["Petra Malá"],
              "the sole participant of a 1:1 call is kept")
        check(TeamsCall.filterNames(["FoD Teasery", "Jan Šebek"], me: "Roman Bílý", meeting: "FoD Teasery") == ["Jan Šebek"],
              "a meeting heading is still dropped")
        check(TeamsCall.filterNames(["Petra Malá"], me: nil, meeting: "Petra Malá | Acme | petra@example.com") == ["Petra Malá"],
              "a call title with organisation keeps the person")

        // Which meeting is 1:1.
        check(TeamsCall.oneToOnePerson(participants: ["Petra Malá"], title: nil, owner: "Roman Bílý") == "Petra Malá", "one participant")
        check(TeamsCall.oneToOnePerson(participants: ["Petra Malá", "Malá Petra", "Roman Bílý"], title: nil, owner: "Roman Bílý") == "Petra Malá",
              "the same person twice and the user are one participant")
        check(TeamsCall.oneToOnePerson(participants: ["Petra Malá", "Jan Šebek"], title: "Petra Malá", owner: "") == nil, "two people are no 1:1")
        check(TeamsCall.oneToOnePerson(participants: [], title: "Petra Malá", owner: "") == "Petra Malá"
              && TeamsCall.oneToOnePerson(participants: [], title: "FoD Teasery", owner: "") == nil,
              "without participants the call title decides")
        // The refine's fallback title: the Teams window title, never a calendar subject named after a person.
        let calendarTitle = TeamsCall.refineTitle(heading: "Tomáš Krejčí", fileTitle: "Tomáš Krejčí",
                                                  origin: MeetingTitles.Origin(source: .calendar, original: nil))
        check(calendarTitle == nil && TeamsCall.oneToOnePerson(participants: [], title: calendarTitle, owner: "") == nil,
              "a calendar meeting named after a person, without participants, is no 1:1 call")
        check(TeamsCall.refineTitle(heading: "Petra Malá", fileTitle: "Petra Malá", origin: nil) == "Petra Malá"
              && TeamsCall.refineTitle(heading: "Rozpočet Q1", fileTitle: "Petra Malá",
                                       origin: MeetingTitles.Origin(source: .summary, original: "Petra Malá")) == "Petra Malá",
              "a call named after a person keeps that person after a summary renamed it")

        // Voices. Unit vectors: e(i) is one voice; mixtures give exact similarities.
        func e(_ i: Int) -> [Float] { (0..<10).map { $0 == i ? 1 : 0 } }
        func mix(_ parts: [(Int, Float)]) -> [Float] {
            var v = [Float](repeating: 0, count: 10)
            for (i, w) in parts { v[i] = w }
            return v
        }
        let simona = SpeakerProfile(name: "Simona Horáková", embedding: e(5), seconds: 300)
        let tomas = SpeakerProfile(name: "Tomáš Krejčí", embedding: e(6), seconds: 300)
        let jan = SpeakerProfile(name: "Jan Šebek", embedding: e(3), seconds: 300)
        let profiles = [simona, tomas, jan]
        let person = "Petra Malá"
        let near60 = mix([(5, 0.6), (1, 0.8)])
        let small = TeamsCall.oneToOneLabels(seconds: ["A": 356, "B": 24, "C": 8], embeddings: ["A": near60, "B": e(2), "C": e(7)],
                                             person: person, profiles: profiles, user: e(0))
        check(small == ["A": person, "B": person, "C": person], "a 1:1 call of three clusters is all the other person (0.60 to a saved voice is no match)")
        let big = TeamsCall.oneToOneLabels(seconds: ["A": 965, "B": 64, "C": 5], embeddings: ["A": e(1), "B": e(2), "C": e(7)],
                                           person: person, profiles: profiles, user: nil)
        check(Set(big.values) == [person] && big.count == 3, "a dominant voice and its split-off clusters are the other person")
        let strong = TeamsCall.oneToOneLabels(seconds: ["A": 300, "D": 50], embeddings: ["A": e(1), "D": mix([(3, 0.9), (4, 0.4359)])],
                                              person: person, profiles: profiles, user: nil)
        check(strong["D"] == "Jan Šebek" && strong["A"] == person, "a strong match to another saved person keeps that name")
        let weak = TeamsCall.oneToOneLabels(seconds: ["A": 300, "W": 40], embeddings: ["A": e(1), "W": mix([(5, 0.64), (6, 0.44), (7, 0.63)])],
                                            person: person, profiles: profiles, user: nil)
        check(weak["W"] == person, "a weak match to another saved person (0.64, margin 0.2) is still the other person")
        let two = TeamsCall.oneToOneLabels(seconds: ["A": 300, "B": 250], embeddings: ["A": e(1), "B": e(2)],
                                           person: person, profiles: [], user: nil)
        check(two == ["A": person], "a second voice with real weight keeps its own label")
        let mine = TeamsCall.oneToOneLabels(seconds: ["A": 300, "M": 30], embeddings: ["A": e(1), "M": e(0)],
                                            person: person, profiles: [], user: e(0))
        check(mine == ["A": person], "a voice like the user's own keeps its label")
        let copy = SpeakerProfile(name: "Jan Šebek kopie", embedding: e(3), seconds: 300)
        check(TeamsCall.strongProfile(for: mix([(3, 0.85), (6, 0.5268)]), in: [jan, copy, tomas])?.embedding == e(3),
              "a copy of a saved voice does not block the margin")
        // A nickname saved beside the full name (the same sample) does not take the other person's voice.
        let nickname = SpeakerProfile(name: "Táta", embedding: e(4), seconds: 315)
        let petra = SpeakerProfile(name: person, embedding: e(4), seconds: 315)
        check(TeamsCall.oneToOneLabels(seconds: ["A": 300], embeddings: ["A": e(4)], person: person, profiles: [nickname, petra, simona], user: nil)
              == ["A": person] && TeamsCall.liveLabel(for: e(4), person: person, profiles: [nickname, petra, simona]) == person,
              "of two copies of one voice the other person's name wins")
        check(TeamsCall.liveLabel(for: e(4), person: "Jan Šebek", profiles: [nickname, petra, simona]) == "Táta",
              "copies of a voice that is not the other person still name it")

        // Live: every unknown remote voice is the person, a saved person by a strong match.
        check(TeamsCall.liveLabel(for: e(1), person: person, profiles: profiles) == person
              && TeamsCall.liveLabel(for: e(2), person: person, profiles: profiles) == person,
              "live: different remote voices of a 1:1 call are all the other person")
        check(TeamsCall.liveLabel(for: e(3), person: person, profiles: profiles) == "Jan Šebek", "live: a strong match keeps the saved name")

        // After the refine: "Host N" and "Ostatní" become the person, the microphone stays.
        let samples = [SpeakerSample(label: "Host 1", embedding: e(1), seconds: 356), SpeakerSample(label: "Host 2", embedding: e(2), seconds: 24),
                       SpeakerSample(label: "Já", embedding: e(0), seconds: 300)]
        let renames = TeamsCall.oneToOneRenames(present: ["Já", "Host 1", "Host 2", "Host 3", "Ostatní", "Osoba 1"], samples: samples,
                                                person: person, profiles: profiles, user: e(0))
        check(Set(renames.map { "\($0.from)>\($0.into)" }) == ["Host 1>Petra Malá", "Host 2>Petra Malá", "Host 3>Petra Malá", "Ostatní>Petra Malá"],
              "a refined 1:1 meeting names its remote labels after the person, not the microphone")

        // A new voice from a 1:1 call, only when it is clear.
        let voice = [SpeakerSample(label: person, embedding: near60, seconds: 356), SpeakerSample(label: person, embedding: e(2), seconds: 24)]
        let created = SpeakerLearning.newFromOneToOne(meeting: "m", person: person, samples: voice, lines: [person: 40],
                                                      profiles: profiles, user: VoiceProfile(embedding: e(0), seconds: 300))
        check(created?.name == person && created?.seconds == 356 && created?.learnedFrom == ["m"], "a clear 1:1 voice is saved as the person")
        let close = SpeakerProfile(name: "Tomáš Krejčí", embedding: mix([(1, 0.875), (8, 0.4841)]), seconds: 300)
        check(SpeakerLearning.newFromOneToOne(meeting: "m", person: person, samples: voice, lines: [person: 40],
                                              profiles: [simona, close], user: nil) == nil, "not when it sounds like a saved person (0.70)")
        check(SpeakerLearning.newFromOneToOne(meeting: "m", person: person, samples: [SpeakerSample(label: person, embedding: e(1), seconds: 30)],
                                              lines: [person: 40], profiles: profiles, user: nil) == nil, "not from 30 s")
        check(SpeakerLearning.newFromOneToOne(meeting: "m", person: person, samples: voice + [SpeakerSample(label: "Host 2", embedding: e(7), seconds: 200)],
                                              lines: [person: 40], profiles: profiles, user: nil) == nil, "not when another remote voice speaks a lot")
        check(SpeakerLearning.newFromOneToOne(meeting: "m", person: person, samples: voice, lines: [person: 40],
                                              profiles: profiles + [SpeakerProfile(name: "Petra Mala", embedding: e(9), seconds: 60)], user: nil) == nil,
              "a saved person is refined by learning, not saved again")
        check(SpeakerLearning.newFromOneToOne(meeting: "m", person: person, samples: voice, lines: [person: 3], profiles: profiles, user: nil) == nil,
              "not from a few lines")
        check(SpeakerLearning.newFromOneToOne(meeting: "m", person: person, samples: voice, lines: [person: 40], profiles: profiles,
                                              user: VoiceProfile(embedding: near60, seconds: 300)) == nil, "not when it sounds like the user")
    }

    /// Saved voices: generic labels are never saved, copies of one sample are cleaned once.
    static func profileCleanup() {
        check(AppModel.isUnsavableName("Host 2") && AppModel.isUnsavableName("Osoba 1") && AppModel.isUnsavableName("Ostatní")
              && AppModel.isUnsavableName("Já") && !AppModel.isUnsavableName("Petra Malá"), "generic labels and the user are never saved as a voice")
        func e(_ i: Int) -> [Float] { (0..<6).map { $0 == i ? 1 : 0 } }
        let list = [
            SpeakerProfile(name: "Host 2", embedding: e(1), seconds: 19, learnedFrom: ["schuzka-2026-12-03_21-38"]),
            SpeakerProfile(name: "Petra Malá", embedding: e(1), seconds: 19, learnedFrom: ["schuzka-2026-12-03_21-38"]),
            SpeakerProfile(name: "Táta", embedding: e(2), seconds: 315.77, learnedFrom: ["schuzka-2026-12-03_12-33"]),
            SpeakerProfile(name: "Jan Šebek", embedding: e(2), seconds: 315.77, learnedFrom: ["schuzka-2026-12-03_12-33"]),
            SpeakerProfile(name: "Jan Šebe", embedding: e(2), seconds: 315.77, learnedFrom: ["schuzka-2026-12-03_12-33"]),
            SpeakerProfile(name: "Tomáš Krejčí", embedding: e(3), seconds: 100),
            // Same voice, different length: not a copy of one sample.
            SpeakerProfile(name: "Simona Horáková", embedding: e(4), seconds: 200),
            SpeakerProfile(name: "Simona Horakova", embedding: e(4), seconds: 80)
        ]
        let cleaned = SpeakerLearning.cleanedProfiles(list)
        let names = cleaned.profiles.map(\.name)
        check(!names.contains("Host 2") && names.contains("Petra Malá"), "a generic name is removed, the named copy stays")
        check(names.contains("Jan Šebek") && !names.contains("Jan Šebe") && names.filter { $0 == "Jan Šebek" }.count == 1,
              "a copy under a shortened name is folded into the longer name")
        check(names.contains("Táta") && cleaned.unrelated.count == 1 && Set(cleaned.unrelated.first ?? []) == ["Táta", "Jan Šebek"],
              "copies under unrelated names are kept and reported")
        check(names.contains("Simona Horáková") && names.contains("Simona Horakova") && names.contains("Tomáš Krejčí") && names.count == 6,
              "voices that are no copies of one sample stay")
        check(names == ["Petra Malá", "Táta", "Jan Šebek", "Tomáš Krejčí", "Simona Horáková", "Simona Horakova"], "the list keeps its order")
        check(SpeakerLearning.cleanedProfiles(cleaned.profiles).removed.isEmpty, "cleaning twice changes nothing more")
        check(AppModel.sameSampleNotice([]) == nil && AppModel.sameSampleNotice(cleaned.unrelated)?.contains("Táta") == true,
              "the user is told once about copies kept under unrelated names")
        check(SpeakerLearning.sameOrTypo("Simona Horakova", "Simona Horáková") && SpeakerLearning.sameOrTypo("Petra Malá", "Petra Malé")
              && !SpeakerLearning.sameOrTypo("Táta", "Jan Šebek") && !SpeakerLearning.sameOrTypo("Roman Bílý", "Tomáš Krejčí"),
              "one name written twice is told from two names")
    }
}
