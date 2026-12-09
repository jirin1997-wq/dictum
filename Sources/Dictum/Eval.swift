import Foundation

/// Measures transcription and speaker labelling on a recording with known content.
/// Runs the same code as a real meeting, without a microphone and without touching the user's data:
///
///     DICTUM_EVAL=<meeting.wav> DICTUM_EVAL_MODE=live|refine [DICTUM_EVAL_PROFILE=<my-voice.wav>
///         | DICTUM_EVAL_PROFILE_JSON=<voice-profile.json copy>] Dictum
///
/// The WAV uses the app's own layout (left = microphone, right = system audio).
/// Prints the transcript between EVAL-BEGIN and EVAL-END, one "speaker|mm:ss|text" line each.
@MainActor
enum EvalHarness {
    static func run(audioPath: String) async {
        let environment = ProcessInfo.processInfo.environment
        let mode = environment["DICTUM_EVAL_MODE"] ?? "refine"
        let audio = URL(fileURLWithPath: audioPath)
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-eval-\(UUID().uuidString).md")
        defer {
            try? FileManager.default.removeItem(at: output)
            try? FileManager.default.removeItem(at: SpeakerSample.sidecarURL(for: output))
        }

        let transcriber = Transcriber()
        do {
            try await transcriber.load { _ in }
        } catch {
            print("EVAL-ERROR model: \(error.localizedDescription)")
            return
        }

        // Optional voice profile, built from a separate recording of "the user".
        var profile: VoiceProfile?
        if let profilePath = environment["DICTUM_EVAL_PROFILE"],
           let sample = try? AudioFile.read(from: URL(fileURLWithPath: profilePath)),
           let result = try? await SpeakerDiarizer.shared.diarize(sample.mic),
           let dominant = result.seconds.max(by: { $0.value < $1.value }),
           let embedding = result.embeddings[dominant.key] {
            profile = VoiceProfile(embedding: embedding, seconds: dominant.value)
        }
        // DICTUM_EVAL_PROFILE_JSON=<path>: a voice profile saved as JSON (a copy of voice-profile.json in a scratch
        // folder). The app's own profile is never read here: Application Support does not follow a fake HOME.
        if let json = environment["DICTUM_EVAL_PROFILE_JSON"] {
            profile = (try? Data(contentsOf: URL(fileURLWithPath: json))).flatMap { try? JSONDecoder().decode(VoiceProfile.self, from: $0) }
        }
        print("EVAL-PROFILE \(profile == nil ? "none" : "loaded")")

        // DICTUM_EVAL_MODE=probe DICTUM_EVAL_FROM=<s> DICTUM_EVAL_LENGTH=<s>: one slice of the microphone
        // channel decoded with several option sets.
        if mode == "probe", let loaded = try? AudioFile.read(from: audio) {
            let from = Int((Double(environment["DICTUM_EVAL_FROM"] ?? "0") ?? 0) * 16_000)
            let length = Int((Double(environment["DICTUM_EVAL_LENGTH"] ?? "6") ?? 6) * 16_000)
            let slice = Array(loaded.mic[min(from, loaded.mic.count)..<min(from + length, loaded.mic.count)])
            for line in await transcriber.probe(slice, language: environment["DICTUM_EVAL_LANGUAGE"]) {
                print("EVAL-PROBE \(line)")
            }
            return
        }

        // DICTUM_EVAL_MODE=phrases: the dictation path. The microphone channel is split at silences of
        // 0.6 s or more and every phrase is transcribed on its own, like separate push-to-talk dictations.
        if mode == "phrases", let loaded = try? AudioFile.read(from: audio) {
            print("EVAL-BEGIN")
            for phrase in Self.phrases(loaded.mic) {
                let slice = Array(loaded.mic[phrase])
                let text = (try? await transcriber.transcribe(slice)) ?? ""
                print("Já|00:00|\(text)")
                if text.isEmpty {
                    // A phrase that came back empty: show what each option set makes of the same audio.
                    print(String(format: "EVAL-EMPTY %.2f s from %.2f s", Double(slice.count) / 16_000, Double(phrase.lowerBound) / 16_000))
                    for line in await transcriber.probe(slice, language: nil) where !line.hasPrefix("prompt words") {
                        print("EVAL-EMPTY \(line)")
                    }
                }
            }
            print("EVAL-END")
            return
        }

        let worker = Notetaker(transcriber: transcriber)
        worker.persistsLearning = false
        let started = Date()
        if mode == "live" {
            await worker.simulateLive(audio: audio, transcript: output, profile: profile)
        } else {
            await worker.refine(audio: audio, transcript: output, title: nil, startedAt: started, profile: profile)
        }
        print(String(format: "EVAL-SECONDS %.1f", Date().timeIntervalSince(started)))

        let text = (try? String(contentsOf: output, encoding: .utf8)) ?? ""
        print("EVAL-BEGIN")
        for entry in AppModel.parse(text) {
            print("\(entry.speaker)|\(entry.time)|\(entry.text)")
        }
        print("EVAL-END")
    }

    /// Sample ranges of the phrases in `samples`, separated by at least 0.6 s of silence.
    static func phrases(_ samples: [Float]) -> [Range<Int>] {
        let frame = 1_600
        var ranges: [Range<Int>] = []
        var start: Int?
        var quiet = 0
        for index in 0..<(samples.count / frame) {
            let slice = samples[(index * frame)..<((index + 1) * frame)]
            let loud = slice.contains { abs($0) > 0.01 }
            if loud {
                if start == nil { start = index * frame }
                quiet = 0
            } else if let begin = start {
                quiet += 1
                if quiet >= 6 {
                    ranges.append(begin..<((index - quiet + 1) * frame))
                    start = nil
                }
            }
        }
        if let begin = start { ranges.append(begin..<samples.count) }
        // A quarter of a second around each phrase, as a held key gives in real dictation.
        return ranges.map { max(0, $0.lowerBound - 4_000)..<min(samples.count, $0.upperBound + 4_000) }
    }
}

/// Runs the refine pass again on a saved meeting, with the steps a finished recording gets (Teams names,
/// same-voice merge, transcript cleanup). Used to re-check old meetings:
///
///     DICTUM_REPROCESS=<meeting.md> Dictum
///
/// The first run keeps the old transcript as <meeting.md>.pre-reprocess. Learning is off, so the voice profile
/// does not change.
@MainActor
enum ReprocessHarness {
    static func run(transcriptPath: String) async {
        let url = URL(fileURLWithPath: transcriptPath)
        let audio = Notetaker.audioURL(for: url)
        guard FileManager.default.fileExists(atPath: audio.path) else {
            print("REPROCESS-SKIP bez zvuku \(url.lastPathComponent)")
            return
        }
        let backup = url.appendingPathExtension("pre-reprocess")
        if !FileManager.default.fileExists(atPath: backup.path), let data = try? Data(contentsOf: url) {
            try? data.write(to: backup)
        }

        let transcriber = Transcriber()
        do {
            try await transcriber.load { _ in }
        } catch {
            print("REPROCESS-ERROR model \(error.localizedDescription)")
            return
        }
        let worker = Notetaker(transcriber: transcriber)
        worker.persistsLearning = false
        let ok = await worker.refine(
            audio: audio, transcript: url, title: AppModel.headingTitle(of: url),
            startedAt: AppModel.startDate(of: url) ?? Date(), profile: VoiceProfile.load(),
            participants: TeamsParticipants.load(for: url))
        guard ok else {
            print("REPROCESS-FAIL \(url.lastPathComponent)")
            return
        }
        let named = SpeakerAttribution.apply(transcript: url, owner: NSFullUserName())
        let merged = SpeakerUnify.mergeSameVoices(transcript: url)
        _ = TranscriptCleanup.improve(url)
        print("REPROCESS-OK \(url.lastPathComponent) pojmenováno=\(named) sloučeno=\(merged.count)")
    }
}
