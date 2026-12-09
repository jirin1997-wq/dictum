import CoreML
import FluidAudio
import Foundation

/// Runs the diarization models on one piece of audio. The app uses FluidAudio (`FluidDiarizerBackend`); the self-test
/// uses a fake, so the load/unload lifecycle of `SpeakerDiarizer` can be checked without models.
protocol DiarizerBackend: AnyObject, Sendable {
    func run(_ samples: [Float]) async throws -> SpeakerDiarizer.Result
}

/// FluidAudio's offline diarizer (segmentation, embeddings, clustering).
final class FluidDiarizerBackend: DiarizerBackend, @unchecked Sendable {
    // Not Sendable, but only read after `prepareModels` (FluidAudio's own contract); predictions may run concurrently.
    private let manager: OfflineDiarizerManager

    private init(manager: OfflineDiarizerManager) {
        self.manager = manager
    }

    static func load(units: MLComputeUnits) async throws -> FluidDiarizerBackend {
        var config = OfflineDiarizerConfig()
        // Evaluation only: try other cluster cut distances on a saved recording (larger = fewer speakers).
        if let value = ProcessInfo.processInfo.environment["DICTUM_EVAL_THRESHOLD"].flatMap({ Double($0) }) {
            config.clustering.threshold = value
        }
        let manager = OfflineDiarizerManager(config: config)
        let configuration = MLModelConfiguration()
        configuration.computeUnits = units
        try await manager.prepareModels(configuration: configuration)
        return FluidDiarizerBackend(manager: manager)
    }

    func run(_ samples: [Float]) async throws -> SpeakerDiarizer.Result {
        let result = try await manager.process(audio: samples)
        var turns: [SpeakerDiarizer.Turn] = []
        var seconds: [String: Double] = [:]
        for segment in result.segments {
            let start = Double(segment.startTimeSeconds)
            let end = Double(segment.endTimeSeconds)
            turns.append(SpeakerDiarizer.Turn(speaker: segment.speakerId, start: start, end: end))
            seconds[segment.speakerId, default: 0] += end - start
        }
        return SpeakerDiarizer.Result(turns: turns, embeddings: result.speakerDatabase ?? [:], seconds: seconds)
    }
}

/// Offline speaker clustering over a whole recording. No fixed cap on speaker count.
/// Runs locally on the CPU and Neural Engine. Models download once on first use.
///
/// One instance for the whole app (`shared`): live recording, the refine pass and voice learning all use it. Until
/// 2026-12-08 every Notetaker and the AppModel had their own copy of the models, on the GPU (FluidAudio's default
/// `.all`). Once a second copy was loaded, every call left GPU memory behind: 21 GB of "IOAccelerator (graphics)" in
/// the app, ~120 MB per call in the leak harness (LeakHarness.swift, DICTUM_LEAK_INSTANCES=2), freed only when every
/// copy was released. One copy on `.all`, or any number on CPU + Neural Engine, stayed flat. So the models now stay off
/// the GPU, there is one copy, and `unload()` frees it when no meeting work is left.
actor SpeakerDiarizer {
    struct Turn: Sendable {
        let speaker: String
        let start: Double
        let end: Double
    }

    struct Result: Sendable {
        let turns: [Turn]
        let embeddings: [String: [Float]]
        let seconds: [String: Double]
    }

    typealias Loader = @Sendable () async throws -> DiarizerBackend

    static let shared = SpeakerDiarizer()

    private let loader: Loader
    private var backend: DiarizerBackend?
    private var loading: Task<DiarizerBackend, Error>?
    /// Diarizations running now (including ones still waiting for the models to load).
    private var active = 0
    /// `unload()` was asked for while a diarization ran: the models are dropped when the last one finishes.
    private var unloadPending = false
    /// How often the models were loaded and dropped (self-test and the leak harness).
    private(set) var loads = 0
    private(set) var unloads = 0
    /// Diarizations that ran the models (the leak harness reports it).
    private(set) var calls = 0

    var isLoaded: Bool { backend != nil }
    var running: Int { active }

    init(loader: Loader? = nil) {
        self.loader = loader ?? {
            let environment = ProcessInfo.processInfo.environment
            let units = SpeakerDiarizer.computeUnits(requested: environment["DICTUM_DIAR_UNITS"],
                                                     macOSMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
            return try await FluidDiarizerBackend.load(units: units)
        }
    }

    /// Where the segmentation, embedding and PLDA models run. FluidAudio's default is `.all`, which lets Core ML put
    /// them on the GPU, where the buffers of every new input shape stayed for the life of the models. CPU + Neural
    /// Engine from macOS 15 on; macOS 14 keeps `.all`, because `.cpuAndNeuralEngine` crashes in libBNNS there
    /// (FluidAudio #878, fixed by Apple in macOS 15). `DICTUM_DIAR_UNITS=all|ane|cpu` overrides it (measurements only).
    nonisolated static func computeUnits(requested: String?, macOSMajor: Int) -> MLComputeUnits {
        switch requested {
        case "all": return .all
        case "cpu": return .cpuOnly
        default: return macOSMajor >= 15 ? .cpuAndNeuralEngine : .all
        }
    }

    /// Loads the models now (they also load on the first `diarize`).
    func prepare() async throws {
        _ = try await acquire()
        release()
    }

    /// Diarizes 16 kHz mono samples. Returns no turns for audio shorter than 1 s (without loading the models).
    func diarize(_ samples: [Float]) async throws -> Result {
        guard samples.count > 16_000 else {
            return Result(turns: [], embeddings: [:], seconds: [:])
        }
        let backend = try await acquire()
        defer { release() }
        calls += 1
        return try await backend.run(samples)
    }

    /// Frees the models. A diarization still running keeps them until it finishes (the actor is reentrant, so this
    /// can run while one awaits the models): they are dropped then, never under it, and no second copy is loaded
    /// meanwhile. The next `diarize` loads them again. True when they were dropped now (or were not loaded).
    @discardableResult
    func unload() -> Bool {
        guard backend != nil || loading != nil else { return true }
        if active > 0 {
            unloadPending = true
            return false
        }
        drop()
        return true
    }

    /// Meeting work starts again (a recording or a refine pass): an unload asked for while the app was idle no longer
    /// applies. Without this the models were dropped the next time no call ran, in the middle of that recording or
    /// refine, and the next call had to load them again (against the 20 s deadline of a live call).
    func cancelPendingUnload() {
        unloadPending = false
    }

    var isUnloadPending: Bool { unloadPending }

    private func acquire() async throws -> DiarizerBackend {
        active += 1
        if let backend { return backend }
        let task: Task<DiarizerBackend, Error>
        if let loading {
            task = loading
        } else {
            let loader = self.loader
            task = Task { try await loader() }
            loading = task
            loads += 1
        }
        do {
            let fresh = try await task.value
            if loading == task { loading = nil }
            if backend == nil { backend = fresh }
            return fresh
        } catch {
            if loading == task { loading = nil }
            release()
            throw error
        }
    }

    private func release() {
        active -= 1
        if active == 0, unloadPending { drop() }
    }

    private func drop() {
        backend = nil
        loading = nil
        unloadPending = false
        unloads += 1
    }

    /// True for the clustering's "no speech in this audio": an answer, not a failure (a silent system channel during a
    /// phone call was reported as a failed diarization and run a second time for nothing).
    nonisolated static func isNoSpeech(_ error: Error) -> Bool {
        if case OfflineDiarizationError.noSpeechDetected = error { return true }
        return false
    }
}

/// Voice profile of the user: one averaged speaker embedding, refined after each meeting.
struct VoiceProfile: Codable {
    var embedding: [Float]
    var seconds: Double

    /// The average weighs at most this much speech: past it a new sample still moves the profile a little
    /// (secs / (600 + secs)), so it keeps following the voice. Until 2026-11-30 learning stopped at 300 s.
    static let windowSeconds: Double = 600
    /// Most of the user's speech one meeting may add.
    static let meetingLearnLimit: Double = 120
    /// Cosine similarity needed to call a cluster "me". Tune on real recordings.
    static let matchThreshold: Float = 0.55
    /// Lowest similarity at which a new sample of the user's own voice (a dictation) may refine the profile.
    /// Low while the profile is young; from 60 s on a colleague's voice (0.42 to the user's in saved meetings)
    /// must not pass.
    static let learnThreshold: Float = 0.35
    static let learnThresholdMature: Float = 0.70

    func learnThreshold() -> Float { seconds >= 60 ? Self.learnThresholdMature : Self.learnThreshold }

    static var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Dictum/voice-profile.json")
    }

    static func load() -> VoiceProfile? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(VoiceProfile.self, from: data)
    }

    static func delete() {
        try? FileManager.default.removeItem(at: fileURL)
    }

    func save() {
        do {
            try FileManager.default.createDirectory(at: Self.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(self).write(to: Self.fileURL, options: .atomic)
        } catch {
            NSLog("Dictum: uložení profilu hlasu selhalo: \(error.localizedDescription)")
        }
    }

    func matches(_ other: [Float]) -> Bool {
        cosine(embedding, other) >= Self.matchThreshold
    }

    /// Running average over a sliding window: `other` weighs `secs` against at most `windowSeconds` of the past.
    mutating func improve(with other: [Float], seconds secs: Double) {
        guard other.count == embedding.count, secs > 0 else { return }
        embedding = slidingAverage(embedding, weight: min(seconds, Self.windowSeconds), other, weight: secs)
        seconds += secs
    }
}

/// Weighted average of two embeddings.
func slidingAverage(_ a: [Float], weight wa: Double, _ b: [Float], weight wb: Double) -> [Float] {
    guard a.count == b.count, wa + wb > 0 else { return a }
    return a.indices.map { (a[$0] * Float(wa) + b[$0] * Float(wb)) / Float(wa + wb) }
}

func cosine(_ a: [Float], _ b: [Float]) -> Float {
    guard a.count == b.count, !a.isEmpty else { return 0 }
    var dot: Float = 0
    var normA: Float = 0
    var normB: Float = 0
    for i in a.indices {
        dot += a[i] * b[i]
        normA += a[i] * a[i]
        normB += b[i] * b[i]
    }
    let denominator = (normA * normB).squareRoot()
    return denominator > 0 ? dot / denominator : 0
}

/// A named person recognised across meetings. Created in Settings → Lidé, or by naming a speaker in a transcript.
struct SpeakerProfile: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var embedding: [Float]
    var seconds: Double
    /// Meetings that already taught this voice (file name without extension), so a meeting refined again
    /// does not count twice. Nil in profiles saved before 2026-11-30.
    var learnedFrom: [String]? = nil

    /// A saved voice names a speaker only this sure and this far ahead of the next person. Unrelated
    /// voices reached 0.56 in saved meetings (2026-11-30), so the old 0.55 let strangers through.
    static let nameThreshold: Float = 0.62
    static let nameMargin: Float = 0.15
    /// The average weighs at most this much speech (see `VoiceProfile.windowSeconds`).
    static let windowSeconds: Double = 600

    static var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Dictum/speaker-profiles.json")
    }

    static func load() -> [SpeakerProfile] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder().decode([SpeakerProfile].self, from: data)) ?? []
    }

    static func save(_ list: [SpeakerProfile]) {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(list).write(to: fileURL, options: .atomic)
        } catch {
            NSLog("Dictum: uložení profilů mluvčích selhalo: \(error.localizedDescription)")
        }
    }

    /// Most similar named profile, when it is at least `nameThreshold` and `nameMargin` ahead of the next one.
    static func best(for embedding: [Float], in list: [SpeakerProfile]) -> SpeakerProfile? {
        let scored = list.map { (profile: $0, score: cosine($0.embedding, embedding)) }.sorted { $0.score > $1.score }
        guard let top = scored.first, top.score >= nameThreshold else { return nil }
        let second = scored.dropFirst().first?.score ?? -1
        guard top.score - second >= nameMargin else { return nil }
        return top.profile
    }

    /// Running average over a sliding window, like `VoiceProfile.improve`.
    mutating func improve(with other: [Float], seconds secs: Double) {
        guard other.count == embedding.count, secs > 0 else { return }
        embedding = slidingAverage(embedding, weight: min(seconds, Self.windowSeconds), other, weight: secs)
        seconds += secs
    }
}

/// Speaker embeddings of one saved meeting, kept next to its transcript so speakers can be named later.
struct SpeakerSample: Codable {
    let label: String
    let embedding: [Float]
    let seconds: Double

    static func sidecarURL(for transcript: URL) -> URL {
        transcript.deletingPathExtension().appendingPathExtension("speakers.json")
    }
}
