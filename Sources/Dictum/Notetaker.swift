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
    /// The app's one diarizer (`SpeakerDiarizer.shared`); the leak harness can hand in its own.
    let diarizer: SpeakerDiarizer
    private var timer: Timer?
    private var startedAt: Date?
    /// When the current recording started: t = 0 of its transcript lines (a moment after the microphone opened).
    var recordingStartedAt: Date? { startedAt }
    private var lastFlushOffset: TimeInterval = 0
    private var outputURL: URL?
    private var meetingTitle: String?
    private var entries: [Entry] = []
    private var flushChain: Task<Void, Never>?
    /// A flush waits in the chain and has not started yet: the next timer tick adds none. A slow model (refine or a
    /// summary on the same Mac) made the chain grow by one flush every 6 s, each holding audio (2026-12-03).
    private var flushQueued = false

    /// Audio of the session (16 kHz mono). While recording, the microphone is kept here only when the spool could not
    /// be opened; the system audio only as a tail for the loudspeaker check of the microphone (`systemBase` is the
    /// index of its first sample). The refine pass loads the whole recording here.
    private var sessionMic: [Float] = []
    private var sessionSystem: [Float] = []
    private var systemBase = 0
    /// Recording audio on disk while recording (crash-safe), assembled into the WAV at stop.
    private var spool: RecordingSpool?
    /// Captured audio not handed to the transcription yet. Capture runs on its own timer, so audio reaches the disk
    /// even while the transcription lags.
    private var undigestedMic: [Float] = []
    private var undigestedSystem: [Float] = []
    /// When the transcript file was last written; it is written at least once a minute even when no chunk finishes.
    private var lastTranscriptWrite = Date.distantPast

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

    init(transcriber: Transcriber, diarizer: SpeakerDiarizer = .shared) {
        self.transcriber = transcriber
        self.diarizer = diarizer
    }

    /// Transcript file of the current or last meeting.
    var currentFile: URL? { outputURL }

    var isRecording: Bool { startedAt != nil }

    /// Name the recording was started with (calendar event or Teams call), nil for an untitled one.
    var title: String? { meetingTitle }

    /// Loudness of the recording right now (0...1): the louder of the microphone and the system audio, from the
    /// buffers that arrived last. Cheap (two locked reads), for the live level bars.
    var liveLevel: Float { max(mic.level, system.level) }

    /// The system channel has carried sound in this recording: the other side of a call is being recorded too.
    var hearsOtherSide: Bool { liveSystemHasSound }

    /// Called on the main actor when `hearsOtherSide` changes: once when the call is first heard, and back to false
    /// when a recording starts or stops. A few calls per meeting, so the owner can publish it for the live card.
    var onHearsOtherSideChange: ((Bool) -> Void)?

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
        systemBase = 0
        undigestedMic.removeAll()
        undigestedSystem.removeAll()
        flushQueued = false
        liveBleedReference.removeAll()
        liveDiarizationPausedUntil = nil
        liveDiarizationTimeouts = 0
        liveSystemLoudBlocks = 0
        micOnlyLabels = MicOnlyLabels()
        liveWaitLogged = false
        lastWrittenMarkdown = nil
        resetPending()
        let url = Self.freeOutputURL(in: Self.outputDirectory(), startedAt: now, title: title)
        outputURL = url
        do {
            spool = try RecordingSpool(transcript: url)
        } catch {
            spool = nil
            Diagnostics.log("zvuk", "průběžný zápis zvuku nejde otevřít, zvuk zůstane v paměti: \(error.localizedDescription)")
        }
        // The file exists from the start, so even a crash in the first minute leaves the meeting behind.
        writeTranscript(startedAt: now)

        timer = Timer.scheduledTimer(withTimeInterval: chunkInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.captureLive()
                self.enqueueFlush(final: false)
                if let startedAt = self.startedAt, Date().timeIntervalSince(self.lastTranscriptWrite) >= 60 {
                    self.writeTranscript(startedAt: startedAt)
                }
            }
        }
    }

    /// Takes the audio captured since the last tick from both sources: to the disk, and to the transcription queue.
    private func captureLive() {
        capture(mic: mic.drain(), system: system.drain())
    }

    private func capture(mic mine: [Float], system theirs: [Float]) {
        if let spool {
            spool.append(mic: mine, system: theirs)
        } else {
            sessionMic.append(contentsOf: mine)
        }
        sessionSystem.append(contentsOf: theirs)
        // The loudspeaker check of a microphone chunk reads the system audio from 1 s before the chunk on, and every
        // chunk starts at `consumedMic` or later: a minute of margin is plenty. With the spool the rest is on disk.
        if spool != nil {
            let keepFrom = consumedMic - 60 * 16_000
            if keepFrom - systemBase > 30 * 16_000 {
                // The system stream can lag the microphone by more than the kept window (restarts of the capture):
                // the base moves by what was really removed, so `sessionSystem[0]` stays sample `systemBase`.
                let drop = min(sessionSystem.count, keepFrom - systemBase)
                sessionSystem.removeFirst(drop)
                systemBase += drop
            }
        }
        undigestedMic.append(contentsOf: mine)
        undigestedSystem.append(contentsOf: theirs)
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
        captureLive()
        enqueueFlush(final: true)
        // A stuck model call must not keep the transcript and the audio from being saved: wait a while, then save what there is.
        _ = await Self.withDeadline(45, "poslední úsek přepisu") { [weak self] in
            await self?.flushChain?.value
            return true
        }
        if let startedAt { writeTranscript(startedAt: startedAt) }
        await saveAudio()
        startedAt = nil
        sessionMic = []
        sessionSystem = []
        systemBase = 0
        return outputURL
    }

    /// Offline speaker clustering. Verified with the FluidAudio CLI on a two-voice test
    /// recording: correct turn boundaries and consistent speaker IDs.
    static let speakerClusteringEnabled = true

    /// Runs `work` and gives up after `seconds`, returning nil. A model call that never returns (FluidAudio or Whisper)
    /// is left behind rather than blocking the meeting: the next chunks go on, and the log says what was skipped.
    /// `priority`: of the work; nil keeps the default. The refine pass asks `.utility`, so its model calls give way to
    /// whatever the user does meanwhile (it ran at default priority, beside the foreground apps, for ~20 min a meeting).
    nonisolated static func withDeadline<T: Sendable>(_ seconds: Double, _ label: String, priority: TaskPriority? = nil,
                                          _ work: @escaping @Sendable () async -> T?) async -> T? {
        await withCheckedContinuation { continuation in
            let gate = OnceGate()
            Task.detached(priority: priority) {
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

    /// `withDeadline` that also gives up, without a log line, as soon as `abort` is set (checked every second): a refine
    /// pass interrupted by a recording returns at once instead of waiting out a clustering deadline of up to 15 min.
    nonisolated static func withDeadline<T: Sendable>(_ seconds: Double, _ label: String, abort: AbortSignal,
                                          priority: TaskPriority? = nil,
                                          _ work: @escaping @Sendable () async -> T?) async -> T? {
        await withCheckedContinuation { continuation in
            let gate = OnceGate()
            Task.detached(priority: priority) {
                let value = await work()
                if gate.claim() { continuation.resume(returning: value) }
            }
            Task.detached {
                let end = Date().addingTimeInterval(seconds)
                while Date() < end {
                    if abort.isSet {
                        if gate.claim() { continuation.resume(returning: nil) }
                        return
                    }
                    try? await Task.sleep(nanoseconds: UInt64(min(1, max(0.01, end.timeIntervalSinceNow)) * 1_000_000_000))
                }
                if gate.claim() {
                    Diagnostics.log("přepis", "\(label) nedokončen do \(Int(seconds)) s, přeskočeno")
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// Chains flushes so that chunks are transcribed and written in order.
    /// A regular tick adds no flush while one still waits (it will take all captured audio); the final one always runs.
    private func enqueueFlush(final: Bool) {
        if !final && flushQueued { return }
        flushQueued = true
        let previous = flushChain
        flushChain = Task { [weak self] in
            await previous?.value
            self?.flushQueued = false
            await self?.flush(final: final)
        }
    }

    private func flush(final: Bool) async {
        guard let startedAt else { return }
        let mine = undigestedMic
        let theirs = undigestedSystem
        undigestedMic.removeAll()
        undigestedSystem.removeAll()
        await ingest(mic: mine, system: theirs, final: final)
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
        // Counted until the channel is known to carry sound (a few 0.5 s blocks, a cheap level check per tick).
        if !liveSystemHasSound {
            liveSystemLoudBlocks += MicVoices.loudBlocks(theirs, upTo: MicVoices.silentBlocks + 1)
        }
        pendingMic.append(contentsOf: mine)
        pendingSystem.append(contentsOf: theirs)
        await drain(.mic, final: final)
        await drain(.system, final: final)
    }

    /// Transcribes the pending audio of one source in pieces of at most `liveMaxChunk`, each ending at a pause.
    private func drain(_ source: Source, final: Bool) async {
        while true {
            // A live call that missed its deadline still runs inside the model: no second one beside it (they piled up
            // on a busy Mac). The audio stays pending and goes with the next tick; at stop it runs anyway.
            if !final, liveTranscribeFlight.isBusy {
                Perf.liveWaited()
                if !liveWaitLogged {
                    liveWaitLogged = true
                    Diagnostics.log("přepis", "živý přepis čeká na předchozí úsek")
                }
                return
            }
            let end = Self.liveChunkEnd(source == .mic ? pendingMic : pendingSystem, final: final)
            guard end > 0 else { return }
            let chunk: [Float]
            let offset: TimeInterval
            if source == .mic {
                chunk = Array(pendingMic.prefix(end))
                pendingMic.removeFirst(end)
                offset = Double(consumedMic) / 16_000
                consumedMic += end
            } else {
                chunk = Array(pendingSystem.prefix(end))
                pendingSystem.removeFirst(end)
                offset = Double(consumedSystem) / 16_000
                consumedSystem += end
            }
            await transcribeChunk(chunk, source: source, offset: offset)
        }
    }

    /// The longest live piece. A backlog (the transcription lagging on a busy Mac) used to go to Whisper as one chunk of
    /// a minute or more, which hit the token limit and was decoded again in halves, quarters and eighths: up to 4× the
    /// work exactly when the Mac was overloaded, and a timeout lost the whole chunk.
    nonisolated static let liveMaxChunk = 25 * 16_000

    /// End of the next live piece of `buffer`: the last pause in it, or in its first `liveMaxChunk` when it is longer.
    /// `final`: the rest goes too (in pieces of at most `liveMaxChunk`).
    static func liveChunkEnd(_ buffer: [Float], final: Bool) -> Int {
        // liveCut of 25 s always finds a cut (a pause, or after 12 s the quietest point).
        if buffer.count > liveMaxChunk { return liveCut(Array(buffer.prefix(liveMaxChunk))) }
        return final ? buffer.count : liveCut(buffer)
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
        // The system audio is kept as a tail while recording (`systemBase`), so the chunk's start is taken relative to it.
        let systemStart = Int((offset * 16_000).rounded()) - systemBase
        if source == .mic, !sessionSystem.isEmpty, samples.count >= BleedGate.block, systemStart >= 0 {
            let check = BleedGate.liveMask(chunk: samples, system: sessionSystem, start: systemStart,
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
        // A phone call or a room: every speech stretch of the microphone gets a label of its own. A Teams call (sound on
        // the system channel) keeps the label of the whole chunk, as before.
        if source == .mic, liveProfile != nil, !liveSystemHasSound {
            let units = Self.speechUnits(samples, minRMS: minRMS)
            await transcribeMicUnits(samples, units.isEmpty ? [0..<samples.count] : units, offset: offset)
            return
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
    private var remoteLabel: String { oneToOnePerson ?? (participants.count == 1 ? participants[0] : "Ostatní") }

    /// The other person when this is a 1:1 call (one other participant): every remote voice is then that person unless
    /// it is clearly another saved person (TeamsCall). The call window's title is not asked here: AppModel.callPeople
    /// already put a call named after a person into the participants, and `meetingTitle` may be a calendar subject
    /// (a scheduled group meeting named after someone is no 1:1 call).
    private var oneToOnePerson: String? {
        TeamsCall.oneToOnePerson(participants: participants, title: nil, owner: NSFullUserName())
    }

    /// Voices heard so far in this meeting, shared by the microphone and the other side of the call.
    private let liveVoices = LiveVoices()
    /// 0.5 s blocks with sound on the system channel so far (counted up to a few). Up to `MicVoices.silentBlocks` the
    /// meeting is a phone call or a room, and the microphone is labelled stretch by stretch (`MicOnlyLabels`).
    private var liveSystemLoudBlocks = 0 {
        didSet {
            let hears = liveSystemHasSound
            if hears != (oldValue > MicVoices.silentBlocks) { onHearsOtherSideChange?(hears) }
        }
    }
    private var liveSystemHasSound: Bool { liveSystemLoudBlocks > MicVoices.silentBlocks }
    private var micOnlyLabels = MicOnlyLabels()
    /// Label of the last remote speaker whose voice could be judged.
    private var lastRemoteLabel: String?
    /// Live diarization back-off: consecutive missed deadlines, and until when it is skipped.
    private var liveDiarizationTimeouts = 0
    private var liveDiarizationPausedUntil: Date?
    private let liveDiarizationFlight = InFlight()
    /// A live Whisper call runs (or one that missed its deadline still runs): the next piece waits for it.
    private let liveTranscribeFlight = InFlight()
    /// "Live transcript waits" is logged once per recording.
    private var liveWaitLogged = false
    /// The transcript as last written, so an unchanged one is not written again (the open window reloads on every write).
    private var lastWrittenMarkdown: String?
    static let liveDiarizationMisses = 2
    static let liveDiarizationPause: TimeInterval = 5 * 60
    /// Refine workers only: set when a recording starts. The pass stops at the next piece and writes nothing; AppModel
    /// runs it again after the recording (the model and the Mac are needed for the live transcript).
    var abortRefine: Bool {
        get { abortSignal.isSet }
        set { abortSignal.set(newValue) }
    }
    /// The same flag, readable off the main actor, so a long model call can stop being waited for (`withDeadline`).
    private let abortSignal = AbortSignal()
    private(set) var refineAborted = false
    /// Refine workers only: the Mac's state (memory, temperature, a call Dictum does not record), set by AppModel.
    /// Nil: the refine never pauses (evaluation, reprocessing).
    var loadState: (@MainActor () -> LoadGovernor.State)?
    /// Priority of the refine pass's heavy work (reading the WAV, the speaker-in-microphone check, diarization,
    /// Whisper). AppModel runs an automatic refine at `.background`, so it stays on the efficiency cores and gives way
    /// to everything else; a refine the user started, the eval and the harnesses keep `.utility`.
    var workPriority: TaskPriority = .utility
    /// Time this refine pass has paused between units so far (`pauseForLoad`), capped at `LoadGovernor.maxRefinePause`.
    private var refinePaused: TimeInterval = 0

    /// Between two refine units: sleeps in `LoadGovernor.pauseStep` steps while a call runs, memory pressure is critical
    /// or the Mac is hot, up to `LoadGovernor.maxRefinePause` per pass in total. Keeps every unit done so far; a recording
    /// that starts meanwhile (`abortRefine`) ends the pause at the next step.
    private func pauseForLoad() async {
        guard let loadState, var reason = LoadGovernor.refinePause(loadState(), pausedSoFar: refinePaused) else { return }
        let began = Date()
        Diagnostics.log("přepis", "zpřesnění pozastaveno: \(reason)")
        while !abortRefine {
            try? await Task.sleep(nanoseconds: UInt64(LoadGovernor.pauseStep * 1_000_000_000))
            let paused = refinePaused + Date().timeIntervalSince(began)
            guard let still = LoadGovernor.refinePause(loadState(), pausedSoFar: paused) else { break }
            reason = still
        }
        let waited = Date().timeIntervalSince(began)
        refinePaused += waited
        Diagnostics.log("přepis", "zpřesnění pokračuje po pauze \(Int(waited)) s (\(reason)\(refinePaused >= LoadGovernor.maxRefinePause ? ", limit pauz vyčerpán" : ""))")
    }

    /// Live voice diarization of a piece, with the deadline and the back-off. Nil: skipped (back-off, a call still
    /// running) or not finished in time; `.some(nil)`: it ran and failed.
    private func liveDiarize(_ samples: [Float]) async -> SpeakerDiarizer.Result?? {
        // Back-off: the call that missed its deadline keeps running in the background. Calling again while one runs, or
        // right after two misses, only piles more work on a busy Mac (2026-12-03: 40 misses in 25 min while a refine ran).
        let now = Date()
        if let until = liveDiarizationPausedUntil, now < until {
            Perf.diarizationSkipped()
            return nil
        }
        guard liveDiarizationFlight.begin() else {
            Perf.diarizationSkipped()
            return nil
        }
        let diarizer = self.diarizer
        let flight = liveDiarizationFlight
        let outcome: SpeakerDiarizer.Result?? = await Self.withDeadline(20, "diarizace hlasu") { () async -> SpeakerDiarizer.Result?? in
            defer { flight.end() }
            return .some(try? await diarizer.diarize(samples))
        }
        Perf.diarized(seconds: Date().timeIntervalSince(now), timedOut: outcome == nil)
        if outcome == nil {
            liveDiarizationTimeouts += 1
            if liveDiarizationTimeouts >= Self.liveDiarizationMisses {
                liveDiarizationTimeouts = 0
                liveDiarizationPausedUntil = now.addingTimeInterval(Self.liveDiarizationPause)
                Diagnostics.log("mluvčí", "živá diarizace \(Self.liveDiarizationMisses)× nedokončena, na \(Int(Self.liveDiarizationPause / 60)) min vypnuta (popisky mluvčích zatím odhadem)")
            }
        } else {
            liveDiarizationTimeouts = 0
        }
        return outcome
    }

    private func liveSpeaker(for samples: [Float], source: Source) async -> String {
        // Other side of the call: one label per person, so a live transcript shows who is speaking.
        // Microphone without a voice profile: everything on it is the user (as before voices were told apart).
        if source == .mic, liveProfile == nil { return "Já" }
        let fallback = source == .system ? (lastRemoteLabel ?? remoteLabel) : "Já"
        guard let outcome = await liveDiarize(samples) else { return fallback }
        guard let result = outcome,
              let dominant = result.seconds.max(by: { $0.value < $1.value }),
              let embedding = result.embeddings[dominant.key] else {
            // Too short to judge (under 1 s): the other side keeps the voice of the last remote speaker,
            // the microphone stays the user.
            if source == .system { return lastRemoteLabel ?? remoteLabel }
            return "Já"
        }
        if source == .system {
            let first = participants.count == 1 ? participants[0] : nil
            // A 1:1 call: no "Host N" numbering, the other person unless a saved person clearly speaks.
            let label = oneToOnePerson.map { TeamsCall.liveLabel(for: embedding, person: $0, profiles: SpeakerProfile.load()) }
                ?? liveVoices.label(for: embedding, prefix: "Host", first: first, named: SpeakerProfile.load())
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

    private func saveAudio() async {
        guard let outputURL else {
            Diagnostics.log("zvuk", "uložení wav přeskočeno: není výstupní soubor")
            return
        }
        let target = Self.audioURL(for: outputURL)
        if let spool {
            // The audio is on disk already: assemble the WAV from the parts, off the main thread.
            self.spool = nil
            let outcome = await Task.detached(priority: .userInitiated) { () -> (frames: Int?, error: String?, status: (mic: Int, system: Int, failure: String?, failing: Bool, unwritten: Int)) in
                spool.close()
                let status = spool.status
                do {
                    return (try RecordingSpool.finalize(transcript: outputURL), nil, status)
                } catch {
                    return (nil, error.localizedDescription, status)
                }
            }.value
            if let frames = outcome.frames {
                let size = (try? FileManager.default.attributesOfItem(atPath: target.path)[.size] as? NSNumber)??.intValue ?? -1
                Diagnostics.log("zvuk", "wav uložen: \(target.lastPathComponent) vzorků=\(outcome.status.mic)/\(outcome.status.system) snímků=\(frames) bajtů=\(size)"
                                + (outcome.status.failure.map { " (zápis během nahrávání selhal: \($0))" } ?? "")
                                + (outcome.status.unwritten > 0 ? " nezapsáno=\(outcome.status.unwritten)" : ""))
            } else {
                // The parts stay on disk when the WAV could not be made: the next launch tries again.
                Diagnostics.log("zvuk", "složení wav selhalo: \(target.lastPathComponent): \(outcome.error ?? "?")")
            }
            return
        }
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
        guard !isRecording else { return false }
        refinePaused = 0
        if abortRefine { refineAborted = true; return false }
        // Decoding a long WAV takes seconds: not on the main thread (it stalled the app after every stop).
        // Scoped, so no second reference to the channels outlives this block: one kept the system channel for the whole
        // refine, and made the microphone's silencing below copy the whole channel instead of working in place.
        var audioRead = false
        do {
            let read = await Task.detached(priority: workPriority) { try? AudioFile.read(from: audio) }.value
            if let read {
                sessionMic = read.mic
                sessionSystem = read.system
                audioRead = true
            }
        }
        if abortRefine {
            sessionMic = []
            sessionSystem = []
            refineAborted = true
            return false
        }
        guard audioRead else { return false }
        systemBase = 0
        outputURL = transcript
        lastWrittenMarkdown = nil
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
        // A silent system channel: a phone call on speaker next to the Mac or a meeting in the room. Every voice is on the
        // microphone, so there is no other side to diarize and no loudspeaker copy to look for.
        // Both passes read the whole recording (a 90 min channel is 350 MB) and took about 20 s on the main thread after a
        // relaunch (2026-12-03 16:13), long enough to delay the start of a new recording: they run in the background.
        // The microphone moves into a box and back, so it is silenced in place and never copied.
        let box = SampleBox(sessionMic)
        sessionMic = []
        let check: (loud: Int, bleed: BleedGate.Analysis?)
        do {
            // In its own scope, so this reference does not keep the system channel alive once it is released below.
            let systemSamples = sessionSystem
            check = await Task.detached(priority: workPriority) { () -> (loud: Int, bleed: BleedGate.Analysis?) in
                let loud = MicVoices.loudBlocks(systemSamples)
                guard loud > 0 else { return (loud, nil) }
                let bleed = BleedGate.analyse(mic: box.samples, system: systemSamples)
                if bleed.gainDB != nil { BleedGate.silence(&box.samples, mask: bleed.mask) }
                return (loud, bleed)
            }.value
        }
        sessionMic = box.samples
        box.samples = []
        if abortRefine { refineAborted = true; return false }
        // The two decisions are apart: voices are told by level only when the system channel is silent, but any sound
        // on it is diarized and transcribed, so a short remote question in a long presentation is never dropped.
        let micOnly = check.loud <= MicVoices.silentBlocks
        let systemHasSound = check.loud > 0
        if micOnly {
            Diagnostics.log("mluvčí", "systémový zvuk je tichý (telefon nebo místnost), hlasy rozlišuji jen na mikrofonu")
        }
        if let bleed = check.bleed, bleed.gainDB != nil {
            let share = Double(bleed.mask.filter { $0 }.count) / Double(max(1, bleed.mask.count))
            let lags = bleed.lags.map(\.lag)
            Diagnostics.log("mluvčí", String(format: "reproduktory v mikrofonu: %.0f %% záznamu, posun %.1f až %.1f s",
                                             100 * share, Double(lags.min() ?? 0) / 16_000, Double(lags.max() ?? 0) / 16_000))
        }

        let named = SpeakerProfile.load()
        // The other side first: its voices tell which microphone voice is only the loudspeakers.
        let systemPart = !systemHasSound ? RefinedSource()
            : await refinedSource(sessionSystem, source: .system, profile: nil, named: named, user: profile)
        // The system channel is done with: released before the microphone's pass (a 90 min channel is about 350 MB of
        // floats, held until the end of the refine before 2026-12-09).
        sessionSystem = []
        if abortRefine { refineAborted = true; return false }
        // A remote voice that is the user (their own voice played back) is no reason to drop the user's turns.
        let micPart = await refinedSource(sessionMic, source: .mic, profile: profile, named: named,
                                          remote: systemPart.voices.filter { voice in !(profile?.matches(voice) ?? false) },
                                          micOnly: micOnly)
        if abortRefine { refineAborted = true; return false }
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

    /// What one clustering attempt gave: its result, "no speech in this audio", or an error.
    private enum Clustered: Sendable {
        case done(SpeakerDiarizer.Result)
        case noSpeech
        case failed(String)

        var result: SpeakerDiarizer.Result? {
            if case .done(let result) = self { return result }
            return nil
        }

        var reason: String? {
            switch self {
            case .done: return nil
            case .noSpeech: return "bez řeči"
            case .failed(let text): return text
            }
        }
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
                               remote: [[Float]] = [], micOnly: Bool = false, user: VoiceProfile? = nil) async -> RefinedSource {
        var output = RefinedSource()
        guard samples.count >= minSamples else { return output }
        let diarizer = self.diarizer
        let deadline = Self.diarizationDeadline(samples: samples.count)
        let side = source == .mic ? "mikrofonu" : "druhé strany"
        let attempt: @Sendable () async -> Clustered = {
            do {
                return .done(try await diarizer.diarize(samples))
            } catch {
                return SpeakerDiarizer.isNoSpeech(error) ? .noSpeech : .failed(error.localizedDescription)
            }
        }
        // A recording that starts meanwhile stops the wait at once (the clustering call itself cannot be cancelled and
        // finishes in the background); no retry then, so an aborted refine never starts a second whole-channel pass.
        var outcome = await Self.withDeadline(deadline, "diarizace schůzky", abort: abortSignal, priority: workPriority, attempt)
        if abortRefine { return output }
        if case .noSpeech? = outcome {
            // Not a failure: there is nobody to tell apart, and a second try would find nobody either.
            Diagnostics.log("mluvčí", "diarizace \(side): bez řeči")
        } else if outcome?.result == nil {
            // A failed clustering (a GPU timeout while the Mac was busy, 2026-11-30) turned the whole channel into
            // "Osoba 1" / "Ostatní" without a word in the log. One more try, and a line in the log either way.
            Diagnostics.log("mluvčí", "diarizace \(side) selhala (\(outcome?.reason ?? "časový limit")), zkouším znovu")
            outcome = await Self.withDeadline(deadline, "diarizace schůzky", abort: abortSignal, priority: workPriority, attempt)
            if abortRefine { return output }
            if outcome?.result == nil {
                Diagnostics.log("mluvčí", "diarizace \(side) selhala i podruhé (\(outcome?.reason ?? "časový limit")), mluvčí na tomto kanálu nebudou rozlišeni")
            }
        }
        let clustering = outcome?.result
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

        // Microphone only (phone on speaker, a room): the user's voice and the loudest other voice by their typical level,
        // for stretches too short for a voice of their own. On the Mac microphone the user is 11–17 dB louder than a phone.
        let seconds = clustering?.seconds ?? [:]
        let levels = micOnly && source == .mic ? MicVoices.clusterLevels(samples, turns: clustering?.turns ?? []) : [:]
        let meCluster = clusterIsMe.filter(\.value).keys.max { (seconds[$0] ?? 0) < (seconds[$1] ?? 0) }
        let quietest = levels.values.min()
        if !persistsLearning, !levels.isEmpty {
            print("EVAL-LEVELS " + levels.sorted { $0.key < $1.key }.map { String(format: "%@=%.1f", $0.key, $0.value) }.joined(separator: " "))
        }
        var dropped = 0

        // The last participant not recognised by voice is the last unknown remote voice, but only when the clustering
        // heard exactly one unknown voice with real speech. Two unknown voices and one free name mean the participant
        // list is short (the compact call window lists a few tiles, or a name did not parse): naming both is wrong.
        let sole = source == .system
            ? Self.soleRemote(clustering?.seconds ?? [:], known: clusterKnown, participants: participants)
            : nil
        // Remote speech the clustering gave to no voice: a person's name only when one remote voice spoke at all.
        let remoteVoices = (clustering?.seconds ?? [:]).values.filter { $0 >= Self.soleVoiceSeconds }.count
        let unassigned = remoteVoices <= 1 ? (sole?.name ?? (participants.count == 1 ? participants[0] : "Ostatní")) : "Ostatní"
        // A 1:1 call: every remote voice is the other person unless it is clearly another saved person, also the
        // clusters split off that person's voice and those weakly like somebody else. Remote speech without a voice
        // stays "Ostatní" here, so the cleanup still drops its junk lines; AppModel names it after the cleanup.
        var oneToOne: [String: String] = [:]
        if source == .system, let person = oneToOnePerson {
            oneToOne = Self.oneToOneClusters(seconds: clustering?.seconds ?? [:], embeddings: embeddings, person: person,
                                             named: named, user: user)
            let renamed = oneToOne.filter { $0.value == person }.count
            Diagnostics.log("mluvčí", "1:1 \(person): shluků \(embeddings.count), z toho přejmenováno \(renamed)")
        }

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
        // Each Whisper call costs ~0.8 s however short the unit (the encoder always reads a 30 s window); on 2026-12-11
        // the refine averaged 5.5 s of audio per call. Turns stay apart on both channels all the same: joining a
        // system cluster's turns across pauses hid echoes from the cleanup, which compares line starts and whole-line
        // text (review of 2026-12-11). The count is logged so a later change can be measured.
        let units = Self.units(samples, turns: clustering?.turns ?? [], minRMS: minRMS)
        Diagnostics.log("přepis", "zpřesnění \(source == .mic ? "mikrofon" : "systém"): úseků \(units.count)")
        for unit in units {
            // A recording started: every further piece (a voice check is a whole diarizer call) waits for the next run.
            if abortRefine { break }
            // A call, critical memory pressure or a hot Mac: wait here, between two units and outside every timed call.
            await pauseForLoad()
            if abortRefine { break }
            let slice = Array(samples[unit.start..<unit.end])
            guard slice.count >= minSamples, Self.audible(slice, minRMS: minRMS) else { continue }

            // The turn's own voice, when it is long enough to judge (1.5 s) and there is something to compare with.
            let judgeVoice = source == .mic && (profile != nil || !named.isEmpty || !remote.isEmpty) && slice.count >= 24_000
            // Microphone only, a stretch outside every turn: its voice is taken before transcribing, because one without
            // speech the diarizer could find and well below the quietest voice is noise. 133 such stretches of the 17:34
            // call each went through Whisper ("šum"). Elsewhere the voice is taken only for turns that gave text.
            let gap = micOnly && unit.cluster == nil
            var own: [Float]? = gap && judgeVoice ? await voice(of: slice) : nil
            let level = gap ? MicVoices.speechLevel(slice[...]) : nil
            if gap, judgeVoice, own == nil, MicVoices.isNoise(level: level, quietest: quietest) {
                dropped += 1
                if !persistsLearning {
                    print(String(format: "EVAL-DROP mic %.1f-%.1f level=%@", Double(unit.start) / 16_000, Double(unit.end) / 16_000,
                                 level.map { String(format: "%.1f", $0) } ?? "-"))
                }
                continue
            }
            guard let raw = await transcribeUnit(slice, depth: 0) else { continue }
            let text = Corrections.apply(raw)
            guard !text.isEmpty else { continue }
            if judgeVoice, !gap, !abortRefine { own = await voice(of: slice) }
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
                    oneToOne[cluster] ?? clusterKnown[cluster] ?? (cluster == sole?.cluster ? sole?.name : nil) ?? number(cluster)
                } ?? unassigned
            } else if let profile {
                let similarity = own.map { cosine(profile.embedding, $0) }
                let isMe = similarity.map { $0 >= VoiceProfile.matchThreshold } ?? (unit.cluster.flatMap { clusterIsMe[$0] } ?? false)
                // Which rule decided, for the evaluation output.
                var rule = "profile"
                if isMe {
                    speaker = "Já"
                    if let own, let similarity, similarity >= Self.confidentSimilarity {
                        output.mine.append((embedding: own, seconds: Double(slice.count) / 16_000, similarity: similarity))
                    }
                } else if likeness < Self.remoteLikeSimilarity, let known = own.flatMap({ SpeakerProfile.best(for: $0, in: named) }) {
                    speaker = known.name
                    rule = "named"
                } else if let cluster = unit.cluster, !clusterBleed.contains(cluster) {
                    // Microphone only for now: calls with system audio keep the rules measured on them.
                    if micOnly, clusterIsMe[cluster] == true, let own, let similarity,
                       MicVoices.staysMine(own: own, similarity: similarity, cluster: cluster, embeddings: embeddings, excluding: clusterBleed) {
                        // The user's own cluster, a voice a little short of the profile but nearest to the user: still the user.
                        speaker = "Já"
                        rule = "mine-cluster"
                    } else {
                        // A cluster that is mostly the user can still hold another person's turns.
                        let mixed = clusterIsMe[cluster] == true
                        speaker = (mixed ? nil : clusterKnown[cluster]) ?? number(mixed ? cluster + "|other" : cluster)
                        rule = mixed ? "other" : "cluster"
                    }
                } else if micOnly, let own, let nearest = MicVoices.nearestCluster(own, in: embeddings, excluding: clusterBleed),
                          nearest.similarity >= MicVoices.nearestSimilarity,
                          clusterIsMe[nearest.cluster] != true || (similarity ?? -1) >= MicVoices.mineFloor {
                    // Speech the clustering did not cover takes the voice it sounds like, not a shared "Osoba" of its own.
                    speaker = clusterIsMe[nearest.cluster] == true ? "Já" : (clusterKnown[nearest.cluster] ?? number(nearest.cluster))
                    spoke.insert(nearest.cluster)
                    rule = "nearest"
                } else if micOnly, own == nil, let level,
                          let pick = MicVoices.pickByLevel(level, from: Double(unit.start) / 16_000, to: Double(unit.end) / 16_000,
                                                           me: meCluster, turns: clustering?.turns ?? [], levels: levels,
                                                           excluding: clusterBleed) {
                    // Too short for a voice of its own: the level tells the user at the Mac from the phone's loudspeaker,
                    // among the voices that spoke around this stretch.
                    switch pick {
                    case .me: speaker = "Já"
                    case .cluster(let cluster): speaker = clusterKnown[cluster] ?? number(cluster); spoke.insert(cluster)
                    case .previous: speaker = output.entries.last?.speaker ?? number("?")
                    case .unknown: speaker = number("?")
                    }
                    switch pick {
                    case .me: rule = "level-me"
                    case .cluster: rule = "level-other"
                    case .previous: rule = "level-previous"
                    case .unknown: rule = "level-unknown"
                    }
                } else {
                    speaker = number("?")
                    rule = "unknown"
                }
                if !persistsLearning {
                    print(String(format: "EVAL-TURN mic %.1f-%.1f cluster=%@ own-similarity=%@ level=%@ rule=%@ -> %@",
                                 Double(unit.start) / 16_000, Double(unit.end) / 16_000, unit.cluster ?? "-",
                                 similarity.map { String(format: "%.2f", $0) } ?? "-",
                                 level.map { String(format: "%.1f", $0) } ?? "-", rule, speaker))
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
        if dropped > 0 { Diagnostics.log("mluvčí", "vynecháno \(dropped) úseků mikrofonu bez řeči (šum pod nejtišším hlasem)") }
        // The sole remote voice keeps its sample under the participant's name, so the voice can be named later.
        for (cluster, embedding) in embeddings where !clusterBleed.contains(cluster) {
            guard clusterIsMe[cluster] == true || loneVoiceIsMe || spoke.contains(cluster) else { continue }
            let label: String
            if clusterIsMe[cluster] == true || loneVoiceIsMe {
                label = "Já"
            } else if let name = oneToOne[cluster] {
                label = name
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

    /// Labels of the remote clusters of a 1:1 call (`TeamsCall.oneToOneLabels`), from the clustering's seconds and voices.
    nonisolated static func oneToOneClusters(seconds: [String: Double], embeddings: [String: [Float]], person: String,
                                             named: [SpeakerProfile], user: VoiceProfile?) -> [String: String] {
        TeamsCall.oneToOneLabels(seconds: seconds, embeddings: embeddings, person: person, profiles: named, user: user?.embedding)
    }

    /// The cluster with the most speech among `clusters` that is not a known person, or nil when there is none.
    static func largestUnknown(_ seconds: [String: Double], among clusters: Set<String>, known: [String: String]) -> String? {
        clusters
            .filter { known[$0] == nil }
            .max { (seconds[$0] ?? 0) < (seconds[$1] ?? 0) }
    }

    /// Voice embedding of a short stretch of audio (its dominant speaker), or nil when none is found.
    private func voice(of samples: [Float]) async -> [Float]? {
        let began = Date()
        defer { Perf.voiceChecked(seconds: Date().timeIntervalSince(began)) }
        guard let result = try? await diarizer.diarize(samples),
              let dominant = result.seconds.max(by: { $0.value < $1.value }) else { return nil }
        return result.embeddings[dominant.key]
    }

    /// Transcribes one unit. A result long enough to have hit Whisper's output limit is thrown away
    /// and the unit is done again in two halves, split at its quietest point.
    private func transcribeUnit(_ samples: [Float], depth: Int) async -> String? {
        guard let segments = await transcribeTimed(samples, depth: depth) else { return nil }
        return segments.map(\.text).joined(separator: " ")
    }

    /// `transcribeUnit` with Whisper's timed segments (seconds from the start of `samples`), hallucinations left out.
    /// The halves of a result cut at the output limit keep their place in time.
    private func transcribeTimed(_ samples: [Float], depth: Int) async -> [Transcriber.Segment]? {
        if abortRefine { return nil }
        let transcriber = self.transcriber
        let began = Date()
        // While recording, the call holds the live flight until the model really returns, also after its deadline.
        let flight = liveTranscribeFlight
        let owned = isRecording && flight.begin()
        // The refine pass is background work; live pieces keep the default priority (they must keep up with the call).
        // A refine unit gets 120 s: at background priority a unit may wait for the efficiency cores, and a unit past
        // its deadline loses its text.
        let transcribed = await Self.withDeadline(isRecording ? 60 : 120, "přepis úseku",
                                                  priority: isRecording ? nil : workPriority, { [meetingLanguage] in
            defer { if owned { flight.end() } }
            return try? await transcriber.transcribeSmart(samples, prompt: false, meetingLanguage: meetingLanguage)
        })
        Perf.transcribed(isRecording ? .live : .refine, audio: Double(samples.count) / 16_000,
                         compute: Date().timeIntervalSince(began), timedOut: transcribed == nil)
        guard let transcribed else { return nil }
        let tokens = transcribed.segments.reduce(0) { $0 + $1.tokenCount }
        if tokens >= truncationTokens, depth < 3, samples.count >= 6 * 16_000 {
            let middle = Self.quietestPoint(samples, from: samples.count / 3, to: samples.count * 2 / 3)
            let left = await transcribeTimed(Array(samples[..<middle]), depth: depth + 1) ?? []
            let shift = Double(middle) / 16_000
            let right = (await transcribeTimed(Array(samples[middle...]), depth: depth + 1) ?? []).map {
                Transcriber.Segment(start: $0.start + shift, end: $0.end + shift, text: $0.text,
                                    avgLogprob: $0.avgLogprob, tokenCount: $0.tokenCount)
            }
            return left + right
        }
        return transcribed.segments.filter { !Self.isHallucination($0.text) }
    }

    /// Which speech stretch each timed segment belongs to: the one it overlaps most, or the nearest one when it overlaps
    /// none (Whisper's times are rounded and can run into a pause). Times in seconds, stretches in samples (16 kHz).
    nonisolated static func unitOwners(_ segments: [(start: Double, end: Double)], units: [Range<Int>]) -> [Int] {
        guard !units.isEmpty else { return segments.map { _ in 0 } }
        return segments.map { segment in
            let start = segment.start * 16_000, end = max(segment.end, segment.start) * 16_000
            var best = 0
            var bestScore = -Double.greatestFiniteMagnitude
            for (index, unit) in units.enumerated() {
                let low = Double(unit.lowerBound), high = Double(unit.upperBound)
                let overlap = min(end, high) - max(start, low)
                // Overlap counts positive; without any, the distance to the stretch counts negative.
                let score = overlap > 0 ? overlap : -max(low - end, start - high, 0) - 1
                if score > bestScore {
                    bestScore = score
                    best = index
                }
            }
            return best
        }
    }

    /// Microphone in a phone call or a room: the chunk is transcribed once (no extra Whisper work), its segments go to
    /// the speech stretches by time, and each stretch gets its own label (`micOnlySpeaker`). Neighbouring stretches of
    /// the same speaker make one line.
    private func transcribeMicUnits(_ samples: [Float], _ units: [Range<Int>], offset: TimeInterval) async {
        guard let segments = await transcribeTimed(samples, depth: 0), !segments.isEmpty else { return }
        let owners = Self.unitOwners(segments.map { (start: $0.start, end: $0.end) }, units: units)
        var texts = [String](repeating: "", count: units.count)
        for (segment, owner) in zip(segments, owners) {
            texts[owner] = texts[owner].isEmpty ? segment.text : texts[owner] + " " + segment.text
        }
        // Drop the first word if it repeats the last word of the microphone's previous chunk (overlap).
        if let first = texts.firstIndex(where: { !$0.isEmpty }),
           let previous = entries.last(where: { $0.source == .mic })?.text.split(separator: " ").last,
           let word = texts[first].split(separator: " ").first,
           word.lowercased().trimmingCharacters(in: .punctuationCharacters)
               == previous.lowercased().trimmingCharacters(in: .punctuationCharacters) {
            texts[first] = texts[first].split(separator: " ").dropFirst().joined(separator: " ")
        }
        var lines: [Entry] = []
        for (unit, raw) in zip(units, texts) {
            let text = Corrections.apply(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let speaker = await micOnlySpeaker(Array(samples[unit]))
            let start = offset + Double(unit.lowerBound) / 16_000
            let end = offset + Double(unit.upperBound) / 16_000
            if var last = lines.last, last.speaker == speaker {
                last.text += " " + text
                last.length = end - last.offset
                lines[lines.count - 1] = last
            } else {
                lines.append(Entry(offset: start, length: end - start, source: .mic, speaker: speaker, text: text))
            }
        }
        guard !lines.isEmpty else { return }
        lastSpeechAt = Date()
        entries.append(contentsOf: lines)
    }

    /// Label of one microphone stretch in a phone call or a room. From 1.5 s on its voice decides
    /// (`MicOnlyLabels.verdict`): the profile (or closer to it than to any other voice and saved person, from
    /// `MicVoices.mineFloor`) is "Já", another voice a cautious `LiveVoices` label. Shorter stretches, new voices under
    /// 3 s, and a voice near the profile at the user's level go by their level (`MicOnlyLabels`).
    private func micOnlySpeaker(_ part: [Float]) async -> String {
        let seconds = Double(part.count) / 16_000
        let level = MicVoices.speechLevel(part[...])
        var voice: String?
        if seconds >= MicOnlyLabels.minVoiceSeconds, let liveProfile, let outcome = await liveDiarize(part), let result = outcome,
           let dominant = result.seconds.max(by: { $0.value < $1.value }), let embedding = result.embeddings[dominant.key] {
            let similarity = cosine(liveProfile.embedding, embedding)
            let named = SpeakerProfile.load()
            // Every voice heard so far and every saved person compete with the profile, so a colleague close to the
            // user's voice is not "Já" just because no other voice has a label yet.
            let others = liveVoices.voices.map { cosine($0.centroid, embedding) } + named.map { cosine($0.embedding, embedding) }
            switch MicOnlyLabels.verdict(matchesProfile: liveProfile.matches(embedding), similarity: similarity, others: others,
                                         savedPerson: SpeakerProfile.best(for: embedding, in: named) != nil,
                                         levelSide: micOnlyLabels.levelPick(level)) {
            case .mine:
                voice = "Já"
            case .byLevel:
                voice = nil
            case .other:
                let side = micOnlyLabels.levelJoinSide(level, voices: liveVoices.voices.map(\.label))
                voice = liveVoices.label(for: embedding, prefix: "Osoba", first: nil, named: named,
                                         cautious: LiveVoices.Caution(seconds: dominant.value, levelSide: side))
            }
        }
        let label = micOnlyLabels.label(seconds: seconds, level: level, voice: voice)
        if ProcessInfo.processInfo.environment["DICTUM_EVAL"] != nil {
            print(String(format: "EVAL-MICUNIT %.1fs level=%@ voice=%@ -> %@", seconds, level.map { String(format: "%.1f", $0) } ?? "-",
                         voice ?? "-", label))
        }
        return label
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
        lastWrittenMarkdown = nil
        entries.removeAll()
        sessionMic.removeAll()
        sessionSystem.removeAll()
        systemBase = 0
        spool = nil
        liveBleedReference.removeAll()
        liveSystemLoudBlocks = 0
        micOnlyLabels = MicOnlyLabels()
        resetPending()

        let step = Int(chunkInterval * 16_000)
        let total = max(loaded.mic.count, loaded.system.count)
        var start = 0
        while start < total {
            let end = min(start + step, total)
            capture(mic: Self.part(loaded.mic, start, end), system: Self.part(loaded.system, start, end))
            let mine = undigestedMic, theirs = undigestedSystem
            undigestedMic.removeAll()
            undigestedSystem.removeAll()
            await ingest(mic: mine, system: theirs, final: end == total)
            start = end
        }
        // Every live line with its time span, to compare the live labels with the refine pass's clusters.
        for entry in entries.sorted(by: { $0.offset < $1.offset }) {
            print(String(format: "EVAL-LIVE %@ %.2f %.2f %@", entry.source == .mic ? "mic" : "system",
                         entry.offset, entry.offset + entry.length, entry.speaker))
        }
        let perf = Perf.take()
        print(String(format: "EVAL-PERF whisper calls=%d audio=%.0fs compute=%.1fs diarize calls=%d compute=%.1fs",
                     perf.refineUnits + perf.liveUnits, perf.refineAudio + perf.liveAudio, perf.refineCompute + perf.liveCompute,
                     perf.diarizeCalls, perf.diarizeSeconds))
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
        lastTranscriptWrite = Date()
        // Silence or inaudible pieces add no line: the file and its date stay, so the open window does not reload it.
        if markdown == lastWrittenMarkdown, FileManager.default.fileExists(atPath: outputURL.path) { return }
        lastWrittenMarkdown = markdown
        do {
            try markdown.write(to: outputURL, atomically: true, encoding: .utf8)
        } catch {
            Diagnostics.log("přepis", "zápis přepisu selhal: \(error.localizedDescription)")
        }
    }

    // MARK: - Helpers

    /// Mic lines that repeat what the other side said at the same moment are the speakers picked up by the
    /// microphone (echo, bleed), not the user's own words. Returns false for those lines.
    /// Word sets are made once per line: the live transcript is written every 6 s, and building them inside the pair
    /// loop cost O(n²) sets on the main thread in a long meeting.
    nonisolated static func echoFlags(_ items: [(isMe: Bool, time: TimeInterval, text: String)]) -> [Bool] {
        let sets = items.map { wordSet($0.text) }
        return items.indices.map { index in
            let mine = items[index]
            guard mine.isMe else { return true }
            let words = sets[index]
            guard words.count >= 3 else { return true }
            let echoed = items.indices.contains { other in
                !items[other].isMe && abs(items[other].time - mine.time) <= 6 && repeats(words, sets[other])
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

    /// A transcript name that no other meeting uses: "schuzka-yyyy-MM-dd_HH-mm Title", with seconds when that is taken
    /// (a second start within the minute: "Pokračovat" after a quick auto-stop, a short call), and " 2", " 3", … after that.
    /// Every variant keeps the stamp `startDate(of:)` and `MeetingTitles.fileTitle` read. Taken means any file of the
    /// meeting exists (transcript, WAV, audio parts): reusing one overwrote the first part's transcript and audio.
    nonisolated static func freeOutputURL(in folder: URL, startedAt: Date, title: String?, withSeconds: Bool = false) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        // Keep the file name safe: no path separators, no colons, bounded length.
        let suffix = title.map { " " + MeetingTitles.fileSafe($0) } ?? ""
        var candidates: [String] = []
        if !withSeconds {
            formatter.dateFormat = "yyyy-MM-dd_HH-mm"
            candidates.append("schuzka-\(formatter.string(from: startedAt))\(suffix)")
        }
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let precise = "schuzka-\(formatter.string(from: startedAt))\(suffix)"
        candidates.append(precise)
        candidates += (2...99).map { "\(precise) \($0)" }
        let manager = FileManager.default
        for name in candidates {
            let transcript = folder.appendingPathComponent("\(name).md")
            let parts = RecordingSpool.partURLs(for: transcript)
            let taken = [transcript, audioURL(for: transcript), parts.mic, parts.system].contains { manager.fileExists(atPath: $0.path) }
            if !taken { return transcript }
        }
        return folder.appendingPathComponent("\(precise) \(UUID().uuidString.prefix(8)).md")
    }
}

/// At most one piece of background work at a time: `begin` is false while one still runs.
final class InFlight: @unchecked Sendable {
    private let lock = NSLock()
    private var running = false

    /// True while one runs, without taking it.
    var isBusy: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    func begin() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if running { return false }
        running = true
        return true
    }

    func end() {
        lock.lock()
        running = false
        lock.unlock()
    }
}

/// A flag set on the main actor and read from background tasks.
final class AbortSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Bool) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

/// Audio handed to a background task and back without a copy: the box holds the only reference, so it can be changed
/// in place there.
final class SampleBox: @unchecked Sendable {
    var samples: [Float]

    init(_ samples: [Float]) {
        self.samples = samples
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
