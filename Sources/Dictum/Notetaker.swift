import Foundation

/// Meeting notetaker. Two passes:
/// 1. Live: records the mic and system audio, transcribes both in short chunks and writes a
///    Markdown file after each chunk, so text appears while people talk.
/// 2. Refine (after stop, from the saved audio): transcribes again in long windows cut at pauses,
///    which is far more accurate, splits the text into timed segments, and gives each segment
///    its speaker from clustering over the whole recording.
@MainActor
final class Notetaker {
    private struct Entry {
        let offset: TimeInterval
        var length: TimeInterval
        let source: Source
        var speaker: String
        var text: String
    }

    private enum Source { case mic, system }

    private let mic = Recorder()
    private let system = ScreenAudioCapture()
    /// Set while stop runs, so the stream closing on purpose is not taken for a failure.
    private var stopping = false
    private let transcriber: Transcriber
    private let diarizer = SpeakerDiarizer()
    private var timer: Timer?
    private var startedAt: Date?
    private var lastFlushOffset: TimeInterval = 0
    private var outputURL: URL?
    private var meetingTitle: String?
    private var entries: [Entry] = []
    private var flushChain: Task<Void, Never>?

    /// Full session audio, kept for the final speaker clustering (16 kHz mono).
    private var sessionMic: [Float] = []
    private var sessionSystem: [Float] = []

    /// Audio that arrived but is not transcribed yet. A live chunk ends at a pause, never in the
    /// middle of a word; what comes after the pause waits here for the next chunk.
    private var pendingMic: [Float] = []
    private var pendingSystem: [Float] = []
    /// Samples of each source already handed to the transcriber (start of the pending audio).
    private var consumedMic = 0
    private var consumedSystem = 0

    /// How often new text appears while recording.
    private let chunkInterval: TimeInterval = 6
    private let minSamples = 8_000   // 0.5 s at 16 kHz
    private let minRMS: Float = 0.005 // below this the chunk is treated as silence
    /// Whisper can write at most 224 tokens for one piece of audio; dense Czech speech reaches that in under
    /// 20 s and the rest is then lost. A result this long has probably hit the limit and is done again in halves.
    /// The prompt takes at most 48 tokens (Transcriber), so a full window returns about 175 text tokens.
    /// Results of 160 or more are treated as cut off at Whisper's limit.
    private let truncationTokens = 160

    /// The user's voice. While recording it tells "Já" from other people on the same microphone.
    private var liveProfile: VoiceProfile?
    /// Mic − system levels of sure loudspeaker bleed heard so far in this meeting (BleedGate.liveMask), newest last.
    private var liveBleedReference: [Float] = []
    /// False in the evaluation harness: nothing is learned or saved outside the given transcript.
    var persistsLearning = true
    /// The language of the whole meeting once it is clear ("cs"), nil while Whisper decides each piece (MeetingLanguage).
    private(set) var meetingLanguage: String?

    init(transcriber: Transcriber) {
        self.transcriber = transcriber
    }

    /// Transcript file of the current or last meeting.
    var currentFile: URL? { outputURL }

    var isRecording: Bool { startedAt != nil }

    func start(title: String? = nil, profile: VoiceProfile? = nil) async throws {
        guard !isRecording else { return }
        system.onStoppedByItself = { [weak self] in
            Task { @MainActor in self?.restartSystemAudio() }
        }
        meetingTitle = title
        liveProfile = profile
        try mic.start()
        do {
            try await system.start()
        } catch {
            mic.stop()
            throw error
        }

        let now = Date()
        startedAt = now
        lastSpeechAt = nil
        lastFlushOffset = 0
        entries.removeAll()
        meetingLanguage = nil
        sessionMic.removeAll()
        sessionSystem.removeAll()
        liveBleedReference.removeAll()
        resetPending()
        outputURL = Self.makeOutputURL(startedAt: now, title: title)

        timer = Timer.scheduledTimer(withTimeInterval: chunkInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.enqueueFlush(final: false) }
        }
    }

    /// The system audio stream ended by itself during a meeting: start it again, a few times, so the other side is
    /// not lost for the rest of the call.
    private func restartSystemAudio(attempt: Int = 1) {
        guard isRecording, !stopping, attempt <= 5 else { return }
        Diagnostics.log("zvuk", "systémový zvuk znovu spouštím, pokus \(attempt)")
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard isRecording, !stopping else { return }
            await system.stop()
            do {
                try await system.start(continuing: true)
                Diagnostics.log("zvuk", "systémový zvuk běží znovu")
            } catch {
                Diagnostics.log("zvuk", "znovu spuštění selhalo: \(error.localizedDescription)")
                restartSystemAudio(attempt: attempt + 1)
            }
        }
    }

    /// Stops both sources, transcribes the rest, saves the audio and returns the transcript file.
    /// The accurate second pass runs separately (`refine`), so the next meeting can start right away.
    func stop() async -> URL? {
        guard isRecording else { return nil }
        stopping = true
        timer?.invalidate()
        timer = nil
        mic.stop()
        _ = await Self.withDeadline(10, "zastavení systémového zvuku") { [system] in
            await system.stop()
            return true
        }
        stopping = false
        enqueueFlush(final: true)
        // A stuck model call must not keep the transcript and the audio from being saved: wait a while, then save what there is.
        _ = await Self.withDeadline(45, "poslední úsek přepisu") { [weak self] in
            await self?.flushChain?.value
            return true
        }
        if let startedAt { writeTranscript(startedAt: startedAt) }
        saveAudio()
        startedAt = nil
        return outputURL
    }

    /// Offline speaker clustering. Verified with the FluidAudio CLI on a two-voice test
    /// recording: correct turn boundaries and consistent speaker IDs.
    static let speakerClusteringEnabled = true

    /// Runs `work` and gives up after `seconds`, returning nil. A model call that never returns (FluidAudio or Whisper)
    /// is left behind rather than blocking the meeting: the next chunks go on, and the log says what was skipped.
    nonisolated static func withDeadline<T: Sendable>(_ seconds: Double, _ label: String,
                                          _ work: @escaping @Sendable () async -> T?) async -> T? {
        await withCheckedContinuation { continuation in
            let gate = OnceGate()
            Task.detached {
                let value = await work()
                if gate.claim() { continuation.resume(returning: value) }
            }
            Task.detached {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if gate.claim() {
                    Diagnostics.log("přepis", "\(label) nedokončen do \(Int(seconds)) s, přeskočeno")
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// Chains flushes so that chunks are transcribed and written in order.
    private func enqueueFlush(final: Bool) {
        let previous = flushChain
        flushChain = Task { [weak self] in
            await previous?.value
            await self?.flush(final: final)
        }
    }

    private func flush(final: Bool) async {
        guard let startedAt else { return }
        await ingest(mic: mic.drain(), system: system.drain(), final: final)
        if meetingLanguage == nil,
           let language = MeetingLanguage.decideLive(entries.map(\.text), elapsed: Date().timeIntervalSince(startedAt)) {
            meetingLanguage = language
            let shares = MeetingLanguage.shares(entries.map(\.text))
            Diagnostics.log("jazyk", String(format: "schůzka je česky (živě, %.0f %% česky, %.0f %% anglicky, %d řádků)",
                                            100 * shares.czech, 100 * shares.english, shares.longLines))
        }
        writeTranscript(startedAt: startedAt)
    }

    private func resetPending() {
        pendingMic.removeAll()
        pendingSystem.removeAll()
        consumedMic = 0
        consumedSystem = 0
    }

    /// Takes newly captured audio of both sources and transcribes everything up to the last pause.
    /// `final`: nothing more will come, so the rest is transcribed as well.
    private func ingest(mic mine: [Float], system theirs: [Float], final: Bool) async {
        sessionMic.append(contentsOf: mine)
        sessionSystem.append(contentsOf: theirs)

        pendingMic.append(contentsOf: mine)
        let micCut = final ? pendingMic.count : Self.liveCut(pendingMic)
        let micChunk = Array(pendingMic.prefix(micCut))
        pendingMic.removeFirst(micCut)
        let micOffset = Double(consumedMic) / 16_000
        consumedMic += micCut

        pendingSystem.append(contentsOf: theirs)
        let systemCut = final ? pendingSystem.count : Self.liveCut(pendingSystem)
        let systemChunk = Array(pendingSystem.prefix(systemCut))
        pendingSystem.removeFirst(systemCut)
        let systemOffset = Double(consumedSystem) / 16_000
        consumedSystem += systemCut

        await transcribeChunk(micChunk, source: .mic, offset: micOffset)
        await transcribeChunk(systemChunk, source: .system, offset: systemOffset)
    }

    /// Where to end the live chunk in `buffer`: the last real pause, so no word is cut in two.
    /// A pause is 300 ms much quieter than the buffer's average. Without one the chunk waits
    /// for more audio (returns 0); after twelve seconds of unbroken speech it is cut at the quietest spot.
    static func liveCut(_ buffer: [Float]) -> Int {
        guard buffer.count >= 3 * 16_000 else { return 0 }
        let frame = 1_600
        let frames = buffer.count / frame
        var energies = [Float](repeating: 0, count: frames)
        for index in 0..<frames {
            var energy: Float = 0
            for sample in buffer[(index * frame)..<((index + 1) * frame)] { energy += sample * sample }
            energies[index] = energy
        }
        let mean = energies.reduce(0, +) / Float(frames)
        // Latest pause of at least 300 ms (three quiet frames; a single quiet frame can be the closure of
        // a "k" or "t" inside a word), but not in the first 1.5 s: a chunk that short gives Whisper too little.
        let quiet = mean * 0.1
        for index in stride(from: frames - 2, through: 16, by: -1)
        where energies[index - 1] < quiet && energies[index] < quiet && energies[index + 1] < quiet {
            return index * frame + frame / 2
        }
        guard buffer.count >= 12 * 16_000 else { return 0 }
        return quietestPoint(buffer, from: buffer.count - 4 * 16_000, to: buffer.count)
    }

    /// Samples before the first 100 ms frame that reaches a tenth of the loudest frame's energy.
    static func leadingSilence(_ samples: [Float]) -> Int {
        let frame = 1_600
        let frames = samples.count / frame
        guard frames > 1 else { return 0 }
        var energies = [Float](repeating: 0, count: frames)
        for index in 0..<frames {
            var energy: Float = 0
            for sample in samples[(index * frame)..<((index + 1) * frame)] { energy += sample * sample }
            energies[index] = energy
        }
        guard let loudest = energies.max(), loudest > 0,
              let first = energies.firstIndex(where: { $0 >= loudest * 0.1 }) else { return 0 }
        return first * frame
    }

    /// Middle of the quietest 100 ms frame of `samples[from..<to]`.
    static func quietestPoint(_ samples: [Float], from: Int, to: Int) -> Int {
        let frame = 1_600
        var best = to
        var bestEnergy = Float.greatestFiniteMagnitude
        var position = max(0, from)
        while position + frame <= min(to, samples.count) {
            var energy: Float = 0
            for index in position..<(position + frame) { energy += samples[index] * samples[index] }
            if energy < bestEnergy {
                bestEnergy = energy
                best = position + frame / 2
            }
            position += frame
        }
        return best
    }

    /// Speech stretches of a chunk, split at pauses of 0.35 s or more. A stretch under 1 s joins its neighbour,
    /// because Whisper drops audio of 1 s or less. Two people who answer each other are two stretches here,
    /// which the diarizer on the whole chunk cannot see (it heard one voice in 9 s of two speakers).
    static func speechUnits(_ samples: [Float], minRMS: Float) -> [Range<Int>] {
        let frame = 320          // 20 ms
        let minPause = 5_600     // 0.35 s
        var ranges: [Range<Int>] = []
        var start: Int?
        var quiet = 0
        var index = 0
        while index + frame <= samples.count {
            var energy: Float = 0
            for i in index..<(index + frame) { energy += samples[i] * samples[i] }
            if (energy / Float(frame)).squareRoot() >= minRMS {
                if start == nil { start = index }
                quiet = 0
            } else if let begin = start {
                quiet += frame
                if quiet >= minPause {
                    ranges.append(begin..<(index + frame - quiet))
                    start = nil
                    quiet = 0
                }
            }
            index += frame
        }
        if let begin = start, begin < samples.count { ranges.append(begin..<samples.count) }

        var merged: [Range<Int>] = []
        for range in ranges {
            if let last = merged.last, last.count < 16_000 || range.count < 16_000 {
                merged[merged.count - 1] = last.lowerBound..<range.upperBound
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    /// System audio with several speakers in one chunk: each stretch is transcribed and labelled on its own.
    private func transcribeUnits(_ samples: [Float], _ units: [Range<Int>], offset: TimeInterval) async {
        for unit in units {
            let part = Array(samples[unit])
            guard part.count >= minSamples, Self.audible(part, minRMS: minRMS),
                  let raw = await transcribeUnit(part, depth: 0) else { continue }
            let text = Corrections.apply(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            // Meeting text teaches no dictation words: its live lines hold Whisper's guesses ("Thank you", "Pay"),
            // which came back as prompt words and then as dictations "Thank, Pay, Pay." (2026-12-02).
            let speaker = await liveSpeaker(for: part, source: .system)
            lastSpeechAt = Date()
            entries.append(Entry(
                offset: offset + Double(unit.lowerBound) / 16_000,
                length: Double(part.count) / 16_000,
                source: .system,
                speaker: speaker,
                text: text
            ))
        }
    }

    private func transcribeChunk(_ chunk: [Float], source: Source, offset: TimeInterval) async {
        var samples = chunk
        // The call heard through the loudspeakers is nobody at the microphone: silenced, so it gives no text and no voice.
        if source == .mic, !sessionSystem.isEmpty, samples.count >= BleedGate.block {
            let check = BleedGate.liveMask(chunk: samples, system: sessionSystem, start: Int((offset * 16_000).rounded()),
                                           gainDB: BleedGate.liveGain(liveBleedReference))
            liveBleedReference = Array((liveBleedReference + check.reference).suffix(200))
            if check.mask.contains(true) { samples = BleedGate.silenced(samples, mask: check.mask) }
        }
        guard samples.count >= minSamples, Self.audible(samples, minRMS: minRMS) else { return }
        if source == .system {
            let units = Self.speechUnits(samples, minRMS: minRMS)
            if units.count > 1 {
                await transcribeUnits(samples, units, offset: offset)
                return
            }
        }
        // A result cut at Whisper's limit is decoded again in halves (transcribeUnit).
        var text = (await transcribeUnit(samples, depth: 0) ?? "")
        // Drop the first word if it repeats the last word of this source's previous chunk (overlap).
        if let previous = entries.last(where: { $0.source == source })?.text.split(separator: " ").last,
           let first = text.split(separator: " ").first,
           first.lowercased().trimmingCharacters(in: .punctuationCharacters)
               == previous.lowercased().trimmingCharacters(in: .punctuationCharacters) {
            text = text.split(separator: " ").dropFirst().joined(separator: " ")
        }
        text = Corrections.apply(text)
        guard !text.isEmpty else { return }
        let speaker = await liveSpeaker(for: samples, source: source)
        lastSpeechAt = Date()
        // The chunk can start with silence (the other side was quiet); the entry starts where speech does.
        let lead = Double(Self.leadingSilence(samples)) / 16_000
        entries.append(Entry(
            offset: offset + lead,
            length: Double(samples.count) / 16_000 - lead,
            source: source,
            speaker: speaker,
            text: text
        ))
    }

    /// Provisional speaker while recording. System audio is always the other side. On the microphone
    /// the chunk's voice is compared with the user's voice profile, when there is one.
    /// People of the open Teams call except the user, set by AppModel. With exactly one other person the
    /// remote side is that person; with several, the remote voices stay numbered until named.
    var participants: [String] = []

    /// When the last transcribed text was written. Auto-stop waits for a quiet time as well as a missing call window.
    private(set) var lastSpeechAt: Date?

    /// Label of the remote side when no voice is known.
    private var remoteLabel: String { participants.count == 1 ? participants[0] : "Ostatní" }

    /// Voices heard so far in this meeting, shared by the microphone and the other side of the call.
    private let liveVoices = LiveVoices()
    /// Label of the last remote speaker whose voice could be judged.
    private var lastRemoteLabel: String?

    private func liveSpeaker(for samples: [Float], source: Source) async -> String {
        // Other side of the call: one label per person, so a live transcript shows who is speaking.
        // Microphone without a voice profile: everything on it is the user (as before voices were told apart).
        if source == .mic, liveProfile == nil { return "Já" }
        let diarizer = self.diarizer
        guard let result = await Self.withDeadline(20, "diarizace hlasu", { try? await diarizer.diarize(samples) }),
              let dominant = result.seconds.max(by: { $0.value < $1.value }),
              let embedding = result.embeddings[dominant.key] else {
            // Too short to judge (under 1 s): the other side keeps the voice of the last remote speaker,
            // the microphone stays the user.
            if source == .system { return lastRemoteLabel ?? remoteLabel }
            return "Já"
        }
        if source == .system {
            let first = participants.count == 1 ? participants[0] : nil
            let label = liveVoices.label(for: embedding, prefix: "Host", first: first, named: SpeakerProfile.load())
            lastRemoteLabel = label
            if ProcessInfo.processInfo.environment["DICTUM_EVAL"] != nil {
                let parts = result.seconds.map { String(format: "%@=%.1fs", $0.key, $0.value) }.sorted()
                print("EVAL-CHUNK \(String(format: "%.1f", Double(samples.count) / 16_000))s clusters[\(parts.joined(separator: " "))] -> \(label)")
            }
            return label
        }
        guard let liveProfile else { return "Já" }
        if liveProfile.matches(embedding) { return "Já" }
        return liveVoices.label(for: embedding, prefix: "Osoba", first: nil, named: SpeakerProfile.load())
    }

    /// Phrases Whisper invents on silence or noise (subtitle credits from its training data).
    nonisolated static let hallucinationMarkers = [
        "titulky vytvořil", "thanks for watching", "thank you for watching",
        "subtitles by", "untertitel der amara", "amara.org"
    ]

    nonisolated static func isHallucination(_ text: String) -> Bool {
        let lower = text.lowercased()
        return hallucinationMarkers.contains { lower.contains($0) }
    }

    // MARK: - Refine pass

    /// Audio of a meeting: same name as the transcript, `.wav`.
    nonisolated static func audioURL(for transcript: URL) -> URL {
        transcript.deletingPathExtension().appendingPathExtension("wav")
    }

    private func saveAudio() {
        guard let outputURL else {
            Diagnostics.log("zvuk", "uložení wav přeskočeno: není výstupní soubor")
            return
        }
        let target = Self.audioURL(for: outputURL)
        do {
            try AudioFile.write(mic: sessionMic, system: sessionSystem, to: target)
            let size = (try? FileManager.default.attributesOfItem(atPath: target.path)[.size] as? NSNumber)??.intValue ?? -1
            Diagnostics.log("zvuk", "wav uložen: \(target.lastPathComponent) vzorků=\(sessionMic.count)/\(sessionSystem.count) bajtů=\(size)")
        } catch {
            Diagnostics.log("zvuk", "uložení wav selhalo: \(target.lastPathComponent) vzorků=\(sessionMic.count): \(error.localizedDescription)")
        }
    }

    /// A stretch of one source that is transcribed in one go: one speaker's turn, in sample indices.
    struct Unit: Equatable {
        var start: Int
        var end: Int
        /// Cluster from speaker clustering; nil for speech the clustering did not cover.
        var cluster: String?
    }

    /// Second pass over a finished meeting, from its saved audio. Overwrites the transcript.
    ///
    /// 1. Speaker clustering finds who spoke when (its turn boundaries are accurate to about 0.2 s).
    /// 2. Every turn is transcribed on its own, so text never mixes two speakers and each piece
    ///    starts and ends at a pause.
    /// 3. On the microphone every turn's own voice is compared with the user's profile. That tells
    ///    "Já" from a colleague even when clustering merges two similar voices.
    ///
    /// Returns false and leaves the transcript alone when the audio is missing or nothing was recognised.
    @discardableResult
    func refine(audio: URL, transcript: URL, title: String?, startedAt: Date, profile: VoiceProfile?, participants names: [String] = []) async -> Bool {
        participants = names
        guard !isRecording, let loaded = try? AudioFile.read(from: audio) else { return false }
        sessionMic = loaded.mic
        sessionSystem = loaded.system
        outputURL = transcript
        meetingTitle = title
        // The language of the meeting from the transcript made while recording. A Czech meeting is decoded with a Czech
        // bias, so short Czech replies no longer come out as English ("Yeah.", "I love you all.").
        let existing = MeetingLanguage.texts(ofTranscript: (try? String(contentsOf: transcript, encoding: .utf8)) ?? "")
        meetingLanguage = MeetingLanguage.decide(existing)
        let shares = MeetingLanguage.shares(existing)
        Diagnostics.log("jazyk", String(format: "%@: %@ (%.0f %% česky, %.0f %% anglicky, %d řádků)", transcript.lastPathComponent,
                                        meetingLanguage == "cs" ? "česky" : "jazyk po úsecích", 100 * shares.czech,
                                        100 * shares.english, shares.longLines))
        if !persistsLearning { print("EVAL-LANGUAGE \(meetingLanguage ?? "auto") cs=\(shares.czech) en=\(shares.english) lines=\(shares.longLines)") }

        // The other side of the call heard through the loudspeakers (no headphones) is silenced on the microphone before
        // clustering and transcription: it formed fake people ("Osoba N", a mic "Jan Šebek") and doubled every line.
        // The lag map also finds it where the channels drifted apart (2026-11-19: up to 33 s).
        let bleed = BleedGate.analyse(mic: sessionMic, system: sessionSystem)
        if bleed.gainDB != nil {
            BleedGate.silence(&sessionMic, mask: bleed.mask)   // in place: a 90 min channel is 350 MB
            let share = Double(bleed.mask.filter { $0 }.count) / Double(max(1, bleed.mask.count))
            let lags = bleed.lags.map(\.lag)
            Diagnostics.log("mluvčí", String(format: "reproduktory v mikrofonu: %.0f %% záznamu, posun %.1f až %.1f s",
                                             100 * share, Double(lags.min() ?? 0) / 16_000, Double(lags.max() ?? 0) / 16_000))
        }

        let named = SpeakerProfile.load()
        // The other side first: its voices tell which microphone voice is only the loudspeakers.
        let systemPart = await refinedSource(sessionSystem, source: .system, profile: nil, named: named)
        // A remote voice that is the user (their own voice played back) is no reason to drop the user's turns.
        let micPart = await refinedSource(sessionMic, source: .mic, profile: profile, named: named,
                                          remote: systemPart.voices.filter { voice in !(profile?.matches(voice) ?? false) })
        let refined = micPart.entries + systemPart.entries
        guard !refined.isEmpty else { return false }
        entries = refined

        saveSpeakerSamples(micPart.samples + systemPart.samples)
        if persistsLearning, var improved = profile, !micPart.mine.isEmpty {
            // At most `meetingLearnLimit` of the user's speech per meeting, the most confident turns first.
            var budget = VoiceProfile.meetingLearnLimit
            for sample in micPart.mine.sorted(by: { $0.similarity > $1.similarity }) where budget > 0 {
                let secs = min(sample.seconds, budget)
                improved.improve(with: sample.embedding, seconds: secs)
                budget -= secs
            }
            improved.save()
        }

        mergeAdjacent()
        writeTranscript(startedAt: startedAt)
        return true
    }

    private struct RefinedSource {
        var entries: [Entry] = []
        /// Cluster voices with their final labels, saved next to the transcript for later naming.
        var samples: [SpeakerSample] = []
        /// Turns that are confidently the user's own voice, for refining the voice profile.
        var mine: [(embedding: [Float], seconds: Double, similarity: Float)] = []
        /// Every voice the clustering found, also those without lines (for the loudspeaker check of the microphone).
        var voices: [[Float]] = []
    }

    /// A microphone voice this like a voice of the other side is the call heard through the loudspeakers, not a
    /// person in the room. Measured 2026-11-26: the loudspeaker cluster on the microphone was 0.75 like Simona's
    /// remote voice and 0.63 like Roman's; different people were never above 0.56 (two people sitting in one room
    /// are two different voices, so they are not caught by this).
    static let bleedSimilarity: Float = 0.65
    /// A microphone voice at least this like a remote voice is not named after a saved person: the loudspeaker
    /// cluster of 2026-11-26 was named "Simona Horáková" on the microphone.
    static let remoteLikeSimilarity: Float = 0.50

    /// The highest similarity of `voice` to any of `remote`, -1 when there is none.
    nonisolated static func remoteLikeness(_ voice: [Float], _ remote: [[Float]]) -> Float {
        remote.map { cosine($0, voice) }.max() ?? -1
    }

    /// Similarity at which a turn is sure enough to be the user to teach the voice profile.
    static let confidentSimilarity: Float = 0.7

    private func refinedSource(_ samples: [Float], source: Source, profile: VoiceProfile?, named: [SpeakerProfile],
                               remote: [[Float]] = []) async -> RefinedSource {
        var output = RefinedSource()
        guard samples.count >= minSamples else { return output }
        let diarizer = self.diarizer
        let deadline = Self.diarizationDeadline(samples: samples.count)
        var clustering = await Self.withDeadline(deadline, "diarizace schůzky", { try? await diarizer.diarize(samples) })
        if clustering == nil {
            // A failed clustering (a GPU timeout while the Mac was busy, 2026-11-30) turned the whole channel into
            // "Osoba 1" / "Ostatní" without a word in the log. One more try, and a line in the log either way.
            Diagnostics.log("mluvčí", "diarizace \(source == .mic ? "mikrofonu" : "druhé strany") selhala, zkouším znovu")
            clustering = await Self.withDeadline(deadline, "diarizace schůzky", { try? await diarizer.diarize(samples) })
            if clustering == nil { Diagnostics.log("mluvčí", "diarizace selhala i podruhé, mluvčí nebudou rozlišeni") }
        }
        let embeddings = clustering?.embeddings ?? [:]
        output.voices = Array(embeddings.values)

        if !persistsLearning {
            // Evaluation runs only: what the clustering found and how close each voice is to the profile.
            for (cluster, seconds) in (clustering?.seconds ?? [:]).sorted(by: { $0.value > $1.value }) {
                let similarity = profile.flatMap { p in embeddings[cluster].map { cosine(p.embedding, $0) } }
                print(String(format: "EVAL-CLUSTER %@ %@ %.1fs similarity=%@", source == .mic ? "mic" : "sys", cluster, seconds,
                             similarity.map { String(format: "%.2f", $0) } ?? "-"))
            }
        }

        // Cluster-level facts: is the whole cluster the user, is it a person saved in Settings → Lidé.
        var clusterIsMe: [String: Bool] = [:]
        var clusterKnown: [String: String] = [:]
        // Microphone clusters that are the loudspeakers: their turns are dropped (the other side has the original).
        var clusterBleed = Set<String>()
        for (cluster, embedding) in embeddings {
            if source == .mic, let profile { clusterIsMe[cluster] = profile.matches(embedding) }
            let likeness = source == .mic ? Self.remoteLikeness(embedding, remote) : -1
            if source == .mic, clusterIsMe[cluster] != true, likeness >= Self.bleedSimilarity {
                clusterBleed.insert(cluster)
                Diagnostics.log("mluvčí", String(format: "hlas mikrofonu %@ je reproduktor (%.2f k druhé straně), %.0f s",
                                                 cluster, likeness, clustering?.seconds[cluster] ?? 0))
                continue
            }
            if likeness >= Self.remoteLikeSimilarity { continue }
            if let known = SpeakerProfile.best(for: embedding, in: named) { clusterKnown[cluster] = known.name }
        }
        var bleedTurns = 0
        // Without a voice profile, a microphone that heard one voice (besides the loudspeakers) only heard the user.
        let loneVoiceIsMe = source == .mic && profile == nil && embeddings.keys.filter { !clusterBleed.contains($0) }.count == 1

        // The last participant not recognised by voice is the last unknown remote voice, but only when the clustering
        // heard exactly one unknown voice with real speech. Two unknown voices and one free name mean the participant
        // list is short (the compact call window lists a few tiles, or a name did not parse): naming both is wrong.
        let sole = source == .system
            ? Self.soleRemote(clustering?.seconds ?? [:], known: clusterKnown, participants: participants)
            : nil
        // Remote speech the clustering gave to no voice: a person's name only when one remote voice spoke at all.
        let remoteVoices = (clustering?.seconds ?? [:]).values.filter { $0 >= Self.soleVoiceSeconds }.count
        let unassigned = remoteVoices <= 1 ? (sole?.name ?? (participants.count == 1 ? participants[0] : "Ostatní")) : "Ostatní"

        var numbered: [String: String] = [:]
        func number(_ key: String) -> String {
            if let name = numbered[key] { return name }
            let name = "\(source == .mic ? "Osoba" : "Host") \(numbered.count + 1)"
            numbered[key] = name
            return name
        }

        // Clusters that gave at least one line. A cluster without lines keeps no voice sample: on 2026-11-23 a
        // loudspeaker-only mic cluster was saved as "Jan Šebek" and could later be merged and learned from.
        var spoke = Set<String>()
        for unit in Self.units(samples, turns: clustering?.turns ?? [], minRMS: minRMS) {
            let slice = Array(samples[unit.start..<unit.end])
            guard slice.count >= minSamples, Self.audible(slice, minRMS: minRMS),
                  let raw = await transcribeUnit(slice, depth: 0) else { continue }
            let text = Corrections.apply(raw)
            guard !text.isEmpty else { continue }

            // The turn's own voice, when it is long enough to judge (1.5 s) and there is something to compare with.
            var own: [Float]?
            if source == .mic, profile != nil || !named.isEmpty || !remote.isEmpty, slice.count >= 24_000 {
                own = await voice(of: slice)
            }
            // The loudspeakers, with or without a voice profile: the turn's own voice is a remote voice, or a short turn
            // of a loudspeaker cluster. The user's own turns stay (checked against the profile first).
            let likeness = source == .mic ? (own.map { Self.remoteLikeness($0, remote) } ?? -1) : -1
            let isMeByVoice = profile.flatMap { p in own.map { cosine(p.embedding, $0) >= VoiceProfile.matchThreshold } } ?? false
            if source == .mic, !isMeByVoice,
               likeness >= Self.bleedSimilarity || (unit.cluster.map { clusterBleed.contains($0) } ?? false) && likeness < 0 {
                bleedTurns += 1
                if !persistsLearning { print(String(format: "EVAL-BLEED mic %.1f %@", Double(unit.start) / 16_000, text)) }
                continue
            }

            var speaker: String
            if source == .system {
                speaker = unit.cluster.map { cluster in
                    clusterKnown[cluster] ?? (cluster == sole?.cluster ? sole?.name : nil) ?? number(cluster)
                } ?? unassigned
            } else if let profile {
                let similarity = own.map { cosine(profile.embedding, $0) }
                let isMe = similarity.map { $0 >= VoiceProfile.matchThreshold } ?? (unit.cluster.flatMap { clusterIsMe[$0] } ?? false)
                if isMe {
                    speaker = "Já"
                    if let own, let similarity, similarity >= Self.confidentSimilarity {
                        output.mine.append((embedding: own, seconds: Double(slice.count) / 16_000, similarity: similarity))
                    }
                } else if likeness < Self.remoteLikeSimilarity, let known = own.flatMap({ SpeakerProfile.best(for: $0, in: named) }) {
                    speaker = known.name
                } else if let cluster = unit.cluster, !clusterBleed.contains(cluster) {
                    // A cluster that is mostly the user can still hold another person's turns.
                    let mixed = clusterIsMe[cluster] == true
                    speaker = (mixed ? nil : clusterKnown[cluster]) ?? number(mixed ? cluster + "|other" : cluster)
                } else {
                    speaker = number("?")
                }
                if !persistsLearning {
                    print(String(format: "EVAL-TURN mic %.1f-%.1f cluster=%@ own-similarity=%@ -> %@",
                                 Double(unit.start) / 16_000, Double(unit.end) / 16_000, unit.cluster ?? "-",
                                 similarity.map { String(format: "%.2f", $0) } ?? "-", speaker))
                }
            } else if loneVoiceIsMe, unit.cluster.map({ !clusterBleed.contains($0) }) ?? true {
                speaker = "Já"
            } else if likeness < Self.remoteLikeSimilarity, let known = own.flatMap({ SpeakerProfile.best(for: $0, in: named) }) {
                speaker = known.name
            } else {
                speaker = unit.cluster.flatMap { clusterBleed.contains($0) ? nil : (clusterKnown[$0] ?? number($0)) } ?? number("?")
            }

            output.entries.append(Entry(
                offset: Double(unit.start) / 16_000,
                length: Double(unit.end - unit.start) / 16_000,
                source: source,
                speaker: speaker,
                text: text
            ))
            if let cluster = unit.cluster { spoke.insert(cluster) }
        }

        if bleedTurns > 0 { Diagnostics.log("mluvčí", "vynecháno \(bleedTurns) úseků mikrofonu, které jsou reproduktor") }
        // The sole remote voice keeps its sample under the participant's name, so the voice can be named later.
        for (cluster, embedding) in embeddings where !clusterBleed.contains(cluster) {
            guard clusterIsMe[cluster] == true || loneVoiceIsMe || spoke.contains(cluster) else { continue }
            let label: String
            if clusterIsMe[cluster] == true || loneVoiceIsMe {
                label = "Já"
            } else if let known = clusterKnown[cluster] {
                label = known
            } else if cluster == sole?.cluster, let name = sole?.name {
                label = name
            } else if let name = numbered[cluster] {
                label = name
            } else {
                continue
            }
            output.samples.append(SpeakerSample(label: label, embedding: embedding, seconds: clustering?.seconds[cluster] ?? 0))
        }
        return output
    }

    /// How long the clustering of a whole source may take: 120 s plus a quarter of the audio's length. A fixed 120 s
    /// skipped the clustering of a 93 min meeting (2026-11-20 18:42), which kept its live transcript with 81 labels.
    nonisolated static func diarizationDeadline(samples: Int) -> Double {
        120 + 0.25 * Double(samples) / 16_000
    }

    /// Speech (seconds) a remote voice needs to count as a person, not a cough or a stray echo.
    nonisolated static let soleVoiceSeconds: Double = 10
    /// Share of the unknown remote speech the largest voice needs to take the one free name when there are more voices.
    nonisolated static let soleDominance: Double = 0.75

    /// The last unknown remote voice and the last participant: exactly one participant is not recognised by voice
    /// (`known`, Settings → Lidé) and the clustering heard exactly one unknown remote voice with `soleVoiceSeconds`
    /// of speech. Nil otherwise.
    nonisolated static func soleRemote(_ seconds: [String: Double], known: [String: String], participants: [String]) -> (cluster: String, name: String)? {
        let free = participants.filter { person in !known.values.contains { TeamsParticipants.isSamePerson($0, person) } }
        guard free.count == 1 else { return nil }
        let unknown = seconds.filter { known[$0.key] == nil && $0.value >= soleVoiceSeconds }
        guard let largest = unknown.max(by: { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) }) else { return nil }
        // One person split into two clusters (common in 1:1 calls): the voice with most of the speech is still that person.
        // Two voices of similar weight (2026-11-23: 107 s and 105 s) are two people, and the list is short.
        let share = largest.value / unknown.values.reduce(0, +)
        guard unknown.count == 1 || share >= soleDominance else { return nil }
        return (largest.key, free[0])
    }

    /// The cluster with the most speech among `clusters` that is not a known person, or nil when there is none.
    static func largestUnknown(_ seconds: [String: Double], among clusters: Set<String>, known: [String: String]) -> String? {
        clusters
            .filter { known[$0] == nil }
            .max { (seconds[$0] ?? 0) < (seconds[$1] ?? 0) }
    }

    /// Voice embedding of a short stretch of audio (its dominant speaker), or nil when none is found.
    private func voice(of samples: [Float]) async -> [Float]? {
        guard let result = try? await diarizer.diarize(samples),
              let dominant = result.seconds.max(by: { $0.value < $1.value }) else { return nil }
        return result.embeddings[dominant.key]
    }

    /// Transcribes one unit. A result long enough to have hit Whisper's output limit is thrown away
    /// and the unit is done again in two halves, split at its quietest point.
    private func transcribeUnit(_ samples: [Float], depth: Int) async -> String? {
        let transcriber = self.transcriber
        guard let transcribed = await Self.withDeadline(60, "přepis úseku", { [meetingLanguage] in try? await transcriber.transcribeSmart(samples, prompt: false, meetingLanguage: meetingLanguage) }) else { return nil }
        let tokens = transcribed.segments.reduce(0) { $0 + $1.tokenCount }
        if tokens >= truncationTokens, depth < 3, samples.count >= 6 * 16_000 {
            let middle = Self.quietestPoint(samples, from: samples.count / 3, to: samples.count * 2 / 3)
            let left = await transcribeUnit(Array(samples[..<middle]), depth: depth + 1) ?? ""
            let right = await transcribeUnit(Array(samples[middle...]), depth: depth + 1) ?? ""
            return [left, right].filter { !$0.isEmpty }.joined(separator: " ")
        }
        return transcribed.segments.map(\.text).filter { !Self.isHallucination($0) }.joined(separator: " ")
    }

    /// Splits a source into units for the refine pass.
    ///
    /// - Each speaker turn becomes a unit, with 0.2 s of lead-in and lead-out.
    /// - Turns of one cluster are joined only when they run on without a pause (under 0.3 s), up to `maxLength`.
    ///   A real pause keeps them apart, because clustering can put two similar voices into one cluster and
    ///   each turn's voice is checked on its own afterwards.
    /// - Longer stretches are cut at pauses.
    /// - Audible audio the clustering did not cover (1.5 s or more) becomes a unit without a cluster,
    ///   so nothing that was said is dropped. With no turns at all, the whole source is such a unit.
    static func units(_ samples: [Float], turns: [SpeakerDiarizer.Turn], minRMS: Float, maxLength: Int = 15 * 16_000) -> [Unit] {
        let padding = 3_200
        var spoken: [Unit] = []
        for turn in turns.sorted(by: { $0.start < $1.start }) {
            let start = max(spoken.last?.end ?? 0, max(0, Int(turn.start * 16_000) - padding))
            let end = min(samples.count, Int(turn.end * 16_000) + padding)
            guard end - start >= 6_400 else { continue }
            if var last = spoken.last, last.cluster == turn.speaker, start - last.end < 4_800, end - last.start <= maxLength {
                last.end = end
                spoken[spoken.count - 1] = last
            } else {
                spoken.append(Unit(start: start, end: end, cluster: turn.speaker))
            }
        }

        // Audible gaps between the turns.
        var all: [Unit] = []
        var cursor = 0
        for unit in spoken + [Unit(start: samples.count, end: samples.count, cluster: nil)] {
            // A gap of half a second or more that contains speech is transcribed too (short replies).
            if unit.start - cursor >= 8_000, audible(Array(samples[cursor..<unit.start]), minRMS: minRMS) {
                all.append(Unit(start: cursor, end: unit.start, cluster: nil))
            }
            if unit.end > unit.start { all.append(unit) }
            cursor = max(cursor, unit.end)
        }

        // Nothing longer than Whisper can write out in one go.
        var result: [Unit] = []
        for unit in all {
            var start = unit.start
            while unit.end - start > maxLength {
                let cut = min(unit.end, cutPoint(samples, from: start, window: maxLength))
                result.append(Unit(start: start, end: cut, cluster: unit.cluster))
                start = cut
            }
            if unit.end > start { result.append(Unit(start: start, end: unit.end, cluster: unit.cluster)) }
        }
        return result
    }

    /// End of the window that starts at `start`: the quietest 100 ms in its last four seconds,
    /// so the cut falls into a pause and not into a word.
    static func cutPoint(_ samples: [Float], from start: Int, window: Int) -> Int {
        let target = start + window
        guard target < samples.count else { return samples.count }
        return quietestPoint(samples, from: max(start + window / 2, target - 4 * 16_000), to: target)
    }

    /// Joins neighbouring segments of one speaker into paragraphs (pause under 2 s, at most 45 s).
    private func mergeAdjacent() {
        var merged: [Entry] = []
        for entry in entries.sorted(by: { $0.offset < $1.offset }) {
            if var last = merged.last,
               last.source == entry.source, last.speaker == entry.speaker,
               entry.offset - (last.offset + last.length) < 2,
               entry.offset + entry.length - last.offset < 45 {
                last.text += " " + entry.text
                last.length = entry.offset + entry.length - last.offset
                merged[merged.count - 1] = last
            } else {
                merged.append(entry)
            }
        }
        entries = merged
    }

    /// Replays saved audio through the live path (chunks cut at pauses, live speaker labels) without
    /// a microphone. Used by the evaluation harness to compare the live pass with the refine pass.
    func simulateLive(audio: URL, transcript: URL, profile: VoiceProfile?) async {
        guard !isRecording, let loaded = try? AudioFile.read(from: audio) else { return }
        liveProfile = profile
        outputURL = transcript
        entries.removeAll()
        sessionMic.removeAll()
        sessionSystem.removeAll()
        liveBleedReference.removeAll()
        resetPending()

        let step = Int(chunkInterval * 16_000)
        let total = max(loaded.mic.count, loaded.system.count)
        var start = 0
        while start < total {
            let end = min(start + step, total)
            await ingest(mic: Self.part(loaded.mic, start, end), system: Self.part(loaded.system, start, end), final: end == total)
            start = end
        }
        writeTranscript(startedAt: Date())
    }

    private static func part(_ samples: [Float], _ from: Int, _ to: Int) -> [Float] {
        guard from < samples.count else { return [] }
        return Array(samples[from..<min(to, samples.count)])
    }

    /// Writes the voices of the meeting's speakers next to the transcript, so a speaker can be named later.
    private func saveSpeakerSamples(_ samples: [SpeakerSample]) {
        guard let outputURL, let data = try? JSONEncoder().encode(samples) else { return }
        try? data.write(to: SpeakerSample.sidecarURL(for: outputURL), options: .atomic)
    }

    // MARK: - Output

    private func writeTranscript(startedAt: Date) {
        guard let outputURL else { return }
        let heading = meetingTitle ?? "Schůzka"
        var markdown = "# \(heading) · \(Self.displayFormatter.string(from: startedAt))\n\n"
        let ordered = entries.sorted(by: { $0.offset < $1.offset })
        let keep = Self.echoFlags(ordered.map { (isMe: $0.source == .mic, time: $0.offset, text: $0.text) })
        for (entry, kept) in zip(ordered, keep) where kept {
            // Loops of one word ("ČNKO, ČNKO, …") come from noise in the audio, not from speech: they stay out of the transcript.
            if RuleSummarizer.isLooping(entry.text) { continue }
            let entryText = RuleSummarizer.denoise(entry.text)
            if entryText.isEmpty || TranscriptCleanup.hasNoWords(entryText) { continue }
            markdown += "**\(entry.speaker)** _\(Self.clock(entry.offset))_: \(entryText)\n\n"
        }
        do {
            try markdown.write(to: outputURL, atomically: true, encoding: .utf8)
        } catch {
            Diagnostics.log("přepis", "zápis přepisu selhal: \(error.localizedDescription)")
        }
    }

    // MARK: - Helpers

    /// Mic lines that repeat what the other side said at the same moment are the speakers picked up by the
    /// microphone (echo, bleed), not the user's own words. Returns false for those lines.
    nonisolated static func echoFlags(_ items: [(isMe: Bool, time: TimeInterval, text: String)]) -> [Bool] {
        items.map { mine in
            guard mine.isMe else { return true }
            let words = wordSet(mine.text)
            guard words.count >= 3 else { return true }
            let echoed = items.contains { other in
                !other.isMe && abs(other.time - mine.time) <= 6 && repeats(words, wordSet(other.text))
            }
            return !echoed
        }
    }

    /// Words of 3 letters or more, lower case.
    nonisolated static func wordSet(_ text: String) -> Set<String> {
        Set(text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init).filter { $0.count >= 3 })
    }

    /// True when 60 % of the microphone line's own words (at least 3) are in the other line. Measured against the
    /// smaller of the two sets, a three-word remote line removed a long sentence of the user's that began the same way.
    nonisolated static func repeats(_ mine: Set<String>, _ other: Set<String>) -> Bool {
        guard mine.count >= 3 else { return false }
        return Double(mine.intersection(other).count) / Double(mine.count) >= 0.6
    }

    /// True when some 0.3 s stretch of `samples` is at least `minRMS` loud. Averaging over the whole piece
    /// would drown a short reply ("Jo, přesně.") in the silence around it.
    static func audible(_ samples: [Float], minRMS: Float) -> Bool {
        let window = 4_800
        guard samples.count >= window else { return rms(samples) >= minRMS }
        var start = 0
        while start + window <= samples.count {
            if rms(Array(samples[start..<(start + window)])) >= minRMS { return true }
            start += window / 2
        }
        return false
    }

    static func rms(_ samples: [Float]) -> Float {
        var sum: Float = 0
        for sample in samples { sum += sample * sample }
        return (sum / Float(samples.count)).squareRoot()
    }

    private static func clock(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    private static let displayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "cs_CZ")
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    /// Folder with all transcripts; created on first use.
    static func outputDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let directory = base.appendingPathComponent("Dictum/Schuzky", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func makeOutputURL(startedAt: Date, title: String?) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm"
        var name = "schuzka-\(formatter.string(from: startedAt))"
        if let title {
            // Keep the file name safe: no path separators, no colons, bounded length.
            let safe = MeetingTitles.fileSafe(title)
            name += " \(safe)"
        }
        return outputDirectory().appendingPathComponent("\(name).md")
    }
}

/// Lets exactly one of two racing continuations through.
final class OnceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if taken { return false }
        taken = true
        return true
    }
}
