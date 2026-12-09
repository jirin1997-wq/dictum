import Foundation

/// Measures the memory of the speaker diarization over many calls, headless:
///
///     DICTUM_LEAKTEST=<meeting.wav> [DICTUM_DIAR_UNITS=all|ane|cpu] [DICTUM_LEAK_CALLS=100] Dictum
///
/// Runs `DICTUM_LEAK_CALLS` diarizations on consecutive 25 s slices of the right (system audio) channel, like the
/// live diarization of a group call, printing the footprint and the seconds per call every `DICTUM_LEAK_EVERY` (25)
/// calls, then unloads the models and prints the footprint again. `DICTUM_LEAK_VARY=1` varies the slice length
/// (2-25 s) as live pieces do. `DICTUM_LEAK_MODE=whole` diarizes the whole channel (or its first
/// `DICTUM_LEAK_SECONDS`) in every call, as the refine pass does. Stops early past `DICTUM_LEAK_LIMIT_MB` (6000).
///
///     DICTUM_LEAKTEST=<meeting.wav> DICTUM_LEAK_MODE=refine [DICTUM_LEAK_CALLS=3] [DICTUM_LEAK_SECONDS=900] Dictum
///
/// Runs the refine pass of the evaluation harness that many times in one process (on the first
/// `DICTUM_LEAK_SECONDS` of the recording, copied to a temporary file), printing the footprint after each.
/// Reads the recording only; writes nothing outside the temporary folder.
@MainActor
enum LeakHarness {
    static func run(audioPath: String) async {
        let environment = ProcessInfo.processInfo.environment
        let calls = max(1, Int(environment["DICTUM_LEAK_CALLS"] ?? "") ?? 100)
        let every = max(1, Int(environment["DICTUM_LEAK_EVERY"] ?? "") ?? 25)
        let limit = Int(environment["DICTUM_LEAK_LIMIT_MB"] ?? "") ?? 6_000
        let units = environment["DICTUM_DIAR_UNITS"] ?? "ane (default)"
        print("LEAK-START pid=\(getpid()) units=\(units) footprint=\(Perf.footprintMegabytes()) MB")
        fflush(stdout)
        let loaded: (mic: [Float], system: [Float])
        do {
            loaded = try AudioFile.read(from: URL(fileURLWithPath: audioPath))
        } catch {
            print("LEAK-ERROR audio: \(error.localizedDescription)")
            return
        }
        // DICTUM_LEAK_INSTANCES=N: N-1 more diarizers are loaded (one call each) and kept alive meanwhile, as the app
        // had them before 2026-12-08 (AppModel, the recording notetaker, each refine worker).
        let extras = await Self.extraInstances(Int(environment["DICTUM_LEAK_INSTANCES"] ?? "") ?? 1, audio: loaded.system)
        if environment["DICTUM_LEAK_MODE"] == "refine" {
            await refine(loaded, calls: calls, limit: limit, seconds: Double(environment["DICTUM_LEAK_SECONDS"] ?? ""))
            await unloadExtras(extras)
            return
        }

        var system = loaded.system
        if let seconds = Double(environment["DICTUM_LEAK_SECONDS"] ?? "") {
            system = Array(system.prefix(Int(seconds * 16_000)))
        }
        // DICTUM_LEAK_MODE=whole: every call diarizes the whole channel, like the refine pass does once per channel.
        let whole = environment["DICTUM_LEAK_MODE"] == "whole"
        print("LEAK-AUDIO \(system.count / 16_000) s of system audio, footprint=\(Perf.footprintMegabytes()) MB")
        let diarizer = SpeakerDiarizer.shared
        let slice = 25 * 16_000
        let slices = max(1, system.count / slice)
        var windowSeconds = 0.0
        var windowCalls = 0
        var failures = 0
        let vary = environment["DICTUM_LEAK_VARY"] == "1"
        for call in 1...calls {
            let start = ((call - 1) % slices) * slice
            // DICTUM_LEAK_VARY=1: lengths from 2 to 25 s in 10 ms steps, like live pieces cut at pauses (each length is a
            // new input shape for the models); otherwise always 25 s.
            let length = vary ? Self.variedLength(call) : slice
            let samples = whole ? system : Array(system[start..<min(start + length, system.count)])
            let began = Date()
            do {
                _ = try await diarizer.diarize(samples)
            } catch {
                if !SpeakerDiarizer.isNoSpeech(error) { failures += 1 }
            }
            let elapsed = Date().timeIntervalSince(began)
            windowSeconds += elapsed
            windowCalls += 1
            let footprint = Perf.footprintMegabytes()
            if call == 1 || call % every == 0 || call == calls {
                print(String(format: "LEAK-CALL %d footprint=%d MB s/call=%.2f (last %d) failures=%d",
                             call, footprint, windowSeconds / Double(windowCalls), windowCalls, failures))
                fflush(stdout)
                windowSeconds = 0
                windowCalls = 0
            }
            if footprint > limit {
                print("LEAK-LIMIT \(footprint) MB > \(limit) MB after \(call) calls, stopping")
                break
            }
        }
        await finish(diarizer)
        await unloadExtras(extras)
    }

    private static func unloadExtras(_ extras: [SpeakerDiarizer]) async {
        guard !extras.isEmpty else { return }
        for extra in extras { await extra.unload() }
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        print("LEAK-UNLOAD-ALL every instance unloaded, footprint=\(Perf.footprintMegabytes()) MB")
        fflush(stdout)
    }

    private static func extraInstances(_ count: Int, audio: [Float]) async -> [SpeakerDiarizer] {
        guard count > 1 else { return [] }
        var extras: [SpeakerDiarizer] = []
        for index in 1..<count {
            let extra = SpeakerDiarizer()
            let slice = Array(audio.dropFirst(index * 400_000).prefix(160_000))
            _ = try? await extra.diarize(slice)
            extras.append(extra)
        }
        print("LEAK-INSTANCES \(count) (\(extras.count) kept alive besides the measured one), footprint=\(Perf.footprintMegabytes()) MB")
        return extras
    }

    /// Samples of call `call` with DICTUM_LEAK_VARY: 2 to 25 s, spread over the range by a fixed stride.
    nonisolated static func variedLength(_ call: Int) -> Int {
        (200 + (call * 7_919) % 2_300) * 160
    }

    private static func finish(_ diarizer: SpeakerDiarizer) async {
        let before = Perf.footprintMegabytes()
        let dropped = await diarizer.unload()
        // Give Core ML a moment to hand its buffers back.
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        print("LEAK-UNLOAD dropped=\(dropped) loads=\(await diarizer.loads) footprint \(before) -> \(Perf.footprintMegabytes()) MB")
        if let hold = Double(ProcessInfo.processInfo.environment["DICTUM_LEAK_HOLD"] ?? "") {
            // Time to look at the process from outside (footprint <pid>) before it exits.
            print("LEAK-HOLD \(Int(hold)) s")
            fflush(stdout)
            try? await Task.sleep(nanoseconds: UInt64(hold * 1_000_000_000))
        }
        fflush(stdout)
    }

    private static func refine(_ loaded: (mic: [Float], system: [Float]), calls: Int, limit: Int, seconds: Double?) async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dictum-leak-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            print("LEAK-ERROR folder: \(error.localizedDescription)")
            return
        }
        let count = seconds.map { min(Int($0 * 16_000), loaded.mic.count) } ?? loaded.mic.count
        let audio = folder.appendingPathComponent("leak.wav")
        do {
            try AudioFile.write(mic: Array(loaded.mic.prefix(count)), system: Array(loaded.system.prefix(count)), to: audio)
        } catch {
            print("LEAK-ERROR copy: \(error.localizedDescription)")
            return
        }
        print("LEAK-AUDIO \(count / 16_000) s copied, footprint=\(Perf.footprintMegabytes()) MB")
        let transcriber = Transcriber()
        do {
            try await transcriber.load { _ in }
        } catch {
            print("LEAK-ERROR model: \(error.localizedDescription)")
            return
        }
        print("LEAK-MODEL footprint=\(Perf.footprintMegabytes()) MB")
        fflush(stdout)
        for run in 1...calls {
            let output = folder.appendingPathComponent("leak-\(run).md")
            // DICTUM_LEAK_FRESH=1: a diarizer of its own for every run, never unloaded (the app before 2026-12-08).
            let fresh = ProcessInfo.processInfo.environment["DICTUM_LEAK_FRESH"] == "1"
            let worker = Notetaker(transcriber: transcriber, diarizer: fresh ? SpeakerDiarizer() : .shared)
            worker.persistsLearning = false
            let began = Date()
            let ok = await worker.refine(audio: audio, transcript: output, title: nil, startedAt: began, profile: nil)
            let footprint = Perf.footprintMegabytes()
            let diarizations = await worker.diarizer.calls
            print(String(format: "LEAK-REFINE %d ok=%@ footprint=%d MB seconds=%.1f RTF=%.3f diarizations(total)=%d", run, ok ? "1" : "0",
                         footprint, Date().timeIntervalSince(began), Date().timeIntervalSince(began) / (Double(count) / 16_000), diarizations))
            fflush(stdout)
            if footprint > limit {
                print("LEAK-LIMIT \(footprint) MB > \(limit) MB after \(run) runs, stopping")
                break
            }
        }
        await finish(SpeakerDiarizer.shared)
    }
}
