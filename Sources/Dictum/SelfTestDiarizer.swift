import CoreML
import Foundation

/// Checks of the shared speaker diarizer: where its models run, and the load/unload lifecycle (with a fake backend,
/// no models are loaded).
extension SelfTest {
    /// Opens when told; a fake diarization waits on it, so it can be caught mid-run.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false
        private var started = 0
        private var concurrent = 0
        private var peak = 0
        var open: Bool { lock.withLock { isOpen } }
        var starts: Int { lock.withLock { started } }
        var mostAtOnce: Int { lock.withLock { peak } }
        func release() { lock.withLock { isOpen = true } }
        func begin() {
            lock.withLock {
                started += 1
                concurrent += 1
                peak = max(peak, concurrent)
            }
        }
        func end() { lock.withLock { concurrent -= 1 } }
    }

    private final class FakeBackend: DiarizerBackend, @unchecked Sendable {
        let gate: Gate?
        init(gate: Gate?) { self.gate = gate }
        func run(_ samples: [Float]) async throws -> SpeakerDiarizer.Result {
            gate?.begin()
            defer { gate?.end() }
            while let gate, !gate.open { try await Task.sleep(nanoseconds: 2_000_000) }
            return SpeakerDiarizer.Result(turns: [SpeakerDiarizer.Turn(speaker: "S1", start: 0, end: Double(samples.count) / 16_000)],
                                          embeddings: ["S1": [1, 0]], seconds: ["S1": Double(samples.count) / 16_000])
        }
    }

    private final class LoadCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var failNext = false
        var count: Int { lock.withLock { value } }
        func add() { lock.withLock { value += 1 } }
    }

    private final class Box: @unchecked Sendable {
        var lines: [String: Bool] = [:]
        var numbers: [String: Int] = [:]
    }

    private struct LoadFailed: Error {}

    static func diarizerLifecycle() {
        // Where the models run: off the GPU from macOS 15 on, never `.cpuAndNeuralEngine` on macOS 14 (libBNNS crash).
        check(SpeakerDiarizer.computeUnits(requested: nil, macOSMajor: 15) == .cpuAndNeuralEngine
              && SpeakerDiarizer.computeUnits(requested: nil, macOSMajor: 26) == .cpuAndNeuralEngine
              && SpeakerDiarizer.computeUnits(requested: "ane", macOSMajor: 27) == .cpuAndNeuralEngine,
              "diarizer: CPU + Neural Engine on macOS 15 and later")
        check(SpeakerDiarizer.computeUnits(requested: nil, macOSMajor: 14) == .all
              && SpeakerDiarizer.computeUnits(requested: "ane", macOSMajor: 14) == .all,
              "diarizer: macOS 14 keeps .all (cpuAndNeuralEngine crashes in libBNNS there)")
        check(SpeakerDiarizer.computeUnits(requested: "all", macOSMajor: 27) == .all
              && SpeakerDiarizer.computeUnits(requested: "cpu", macOSMajor: 27) == .cpuOnly,
              "diarizer: DICTUM_DIAR_UNITS overrides the choice for measurements")
        check(SpeakerDiarizer.shared === SpeakerDiarizer.shared
              && Notetaker(transcriber: Transcriber()).diarizer === SpeakerDiarizer.shared,
              "diarizer: recording and refine workers use the one shared instance")
        check(LeakHarness.variedLength(1) != LeakHarness.variedLength(2)
              && (1...500).allSatisfy { (32_000...400_000).contains(LeakHarness.variedLength($0)) },
              "leak harness: varied pieces are 2 to 25 s long")

        let box = Box()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            // Plain lifecycle: short audio loads nothing, the first call loads, unload frees, the next call reloads.
            let loads = LoadCounter()
            let plain = SpeakerDiarizer(loader: {
                loads.add()
                return FakeBackend(gate: nil)
            })
            let short = try? await plain.diarize([Float](repeating: 0, count: 8_000))
            box.lines["short"] = short?.turns.isEmpty == true && loads.count == 0
            let first = try? await plain.diarize([Float](repeating: 0, count: 32_000))
            _ = try? await plain.diarize([Float](repeating: 0, count: 48_000))
            box.lines["loadOnce"] = first?.turns.count == 1 && loads.count == 1
            let loadedBefore = await plain.isLoaded
            let droppedNow = await plain.unload()
            let loadedAfter = await plain.isLoaded
            box.lines["unloadIdle"] = loadedBefore && droppedNow && !loadedAfter
            box.lines["unloadEmpty"] = await plain.unload()
            _ = try? await plain.diarize([Float](repeating: 0, count: 32_000))
            box.lines["reload"] = loads.count == 2
            box.numbers["loads"] = await plain.loads
            box.numbers["unloads"] = await plain.unloads

            // Unload while a diarization runs: deferred until it ends; a call meanwhile loads no second copy.
            let gate = Gate()
            let gatedLoads = LoadCounter()
            let gated = SpeakerDiarizer(loader: {
                gatedLoads.add()
                try await Task.sleep(nanoseconds: 20_000_000)
                return FakeBackend(gate: gate)
            })
            let running = Task { try await gated.diarize([Float](repeating: 0, count: 32_000)) }
            let second = Task { try await gated.diarize([Float](repeating: 0, count: 32_000)) }
            var waited = 0
            while gate.starts < 2, waited < 2_000 {
                try? await Task.sleep(nanoseconds: 2_000_000)
                waited += 1
            }
            let midDrop = await gated.unload()
            let midLoaded = await gated.isLoaded
            let midRunning = await gated.running
            let third = Task { try await gated.diarize([Float](repeating: 0, count: 32_000)) }
            try? await Task.sleep(nanoseconds: 20_000_000)
            box.lines["deferred"] = !midDrop && midLoaded && midRunning == 2 && gatedLoads.count == 1
            gate.release()
            let results = [try? await running.value, try? await second.value, try? await third.value]
            box.lines["finished"] = results.allSatisfy { $0?.turns.count == 1 }
            let loadedAtEnd = await gated.isLoaded
            let runningAtEnd = await gated.running
            box.lines["droppedAfter"] = !loadedAtEnd && runningAtEnd == 0 && gatedLoads.count == 1
            box.numbers["peak"] = gate.mostAtOnce

            // Meeting work starts while an idle unload waits for a straggling call: the pending unload is dropped, so the
            // models stay loaded between the calls of that work instead of being freed under it.
            let lateGate = Gate()
            let lateLoads = LoadCounter()
            let late = SpeakerDiarizer(loader: {
                lateLoads.add()
                return FakeBackend(gate: lateGate)
            })
            let straggler = Task { try await late.diarize([Float](repeating: 0, count: 32_000)) }
            var lateWaited = 0
            while lateGate.starts < 1, lateWaited < 2_000 {
                try? await Task.sleep(nanoseconds: 2_000_000)
                lateWaited += 1
            }
            let lateDrop = await late.unload()
            let pendingBefore = await late.isUnloadPending
            await late.cancelPendingUnload()
            let pendingAfter = await late.isUnloadPending
            lateGate.release()
            _ = try? await straggler.value
            let keptLoaded = await late.isLoaded
            _ = try? await late.diarize([Float](repeating: 0, count: 32_000))
            let lateUnloads = await late.unloads
            box.lines["cancelPending"] = !lateDrop && pendingBefore && !pendingAfter && keptLoaded
                && lateLoads.count == 1 && lateUnloads == 0
            let droppedLater = await late.unload()
            let loadedLater = await late.isLoaded
            box.lines["unloadAfterCancel"] = droppedLater && !loadedLater

            // A failed load: the call throws, nothing stays counted as running, the next call loads again.
            let failing = LoadCounter()
            let flaky = SpeakerDiarizer(loader: {
                failing.add()
                if failing.count == 1 { throw LoadFailed() }
                return FakeBackend(gate: nil)
            })
            let failed = (try? await flaky.diarize([Float](repeating: 0, count: 32_000))) == nil
            let afterFail = await flaky.running
            let retried = try? await flaky.diarize([Float](repeating: 0, count: 32_000))
            box.lines["loadFailure"] = failed && afterFail == 0 && retried?.turns.count == 1 && failing.count == 2
            done.signal()
        }
        _ = done.wait(timeout: .now() + 20)
        check(box.lines["short"] == true, "diarizer: audio under 1 s loads no models")
        check(box.lines["loadOnce"] == true, "diarizer: the models load once for many calls")
        check(box.lines["unloadIdle"] == true && box.lines["unloadEmpty"] == true, "diarizer: unload frees idle models")
        check(box.lines["reload"] == true && box.numbers["loads"] == 2 && box.numbers["unloads"] == 1,
              "diarizer: the next call after unload loads them again (loads \(box.numbers["loads"] ?? -1), unloads \(box.numbers["unloads"] ?? -1))")
        check(box.lines["deferred"] == true,
              "diarizer: unload during a running diarization waits for it, and no second copy is loaded meanwhile")
        check(box.lines["finished"] == true && box.lines["droppedAfter"] == true,
              "diarizer: the running calls finish, then the models are dropped (at once: \(box.numbers["peak"] ?? -1))")
        check(box.lines["loadFailure"] == true, "diarizer: a failed load is retried on the next call")
        check(box.lines["cancelPending"] == true,
              "diarizer: a recording or refine starting cancels an idle unload still waiting for a running call")
        check(box.lines["unloadAfterCancel"] == true, "diarizer: after a cancelled unload, the next idle unload frees the models")
    }
}
