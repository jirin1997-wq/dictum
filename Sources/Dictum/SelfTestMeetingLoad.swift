import CoreML
import Foundation

/// Checks of the meeting-load fixes of 2026-12-10: memory pressure, the load governor, the Whisper decode cap, the
/// quiet dictation press, the Ollama unload request and the model line.
extension SelfTest {
    static func meetingLoadRules() {
        pressureRules()
        governorRules()
        decodeCapRules()
        quietPressRules()
        ollamaUnloadRules()
        wiringRules()
        bleedMathRules()
    }

    /// BleedGate's vDSP math against the plain two-pass loops it replaced (2026-12-11).
    private static func bleedMathRules() {
        func plainPearson(_ a: [Float], _ b: [Float]) -> Float {
            let n = min(a.count, b.count)
            let ma = a.prefix(n).reduce(0, +) / Float(n), mb = b.prefix(n).reduce(0, +) / Float(n)
            var ab: Float = 0, aa: Float = 0, bb: Float = 0
            for k in 0..<n { ab += (a[k] - ma) * (b[k] - mb); aa += (a[k] - ma) * (a[k] - ma); bb += (b[k] - mb) * (b[k] - mb) }
            return aa > 1e-4 && bb > 1e-4 ? ab / (aa * bb).squareRoot() : -1
        }
        var seed: UInt64 = 7
        func next() -> Float {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(seed >> 40) / Float(1 << 24) - 0.5
        }
        let a = (0..<240).map { _ in next() }, b = (0..<240).map { _ in next() }
        let mixed = zip(a, b).map { $0 * 0.7 + $1 * 0.3 }
        check(abs(BleedGate.pearson(a[...], mixed[...]) - plainPearson(a, mixed)) < 1e-4
              && abs(BleedGate.pearson(a[...], b[...]) - plainPearson(a, b)) < 1e-4,
              "bleed math: vDSP correlation equals the plain loop")
        check(abs(BleedGate.pearson(a[...], a[...]) - 1) < 1e-4, "bleed math: a series correlates 1 with itself")
        let flat = [Float](repeating: -3.2, count: 200)
        check(BleedGate.pearson(flat[...], a[...]) == -1 && BleedGate.pearson(a[..<9], a[..<9]) == -1,
              "bleed math: a flat or too short series gives -1")
        check(abs(BleedGate.pearson(a[40...], mixed[40...]) - plainPearson(Array(a[40...]), Array(mixed[40...]))) < 1e-4,
              "bleed math: slices that do not start at 0 are read from their own start")
        let tone = [Float](repeating: 0.1, count: 1_600)
        check(abs(BleedGate.decibels(tone[...]) - (-20)) < 0.01 && BleedGate.decibels([Float]()[...]) == -120,
              "bleed math: decibels of 0.1 is -20 dB, nothing is -120 dB")
        let env = BleedGate.envelope(a[3...], frame: 40)
        let expected: [Float] = (0..<(237 / 40)).map { i in
            let part = a[(3 + i * 40)..<(3 + i * 40 + 40)]
            return Foundation.log((part.map { $0 * $0 }.reduce(0, +) / 40).squareRoot() + 1e-4)
        }
        check(env.count == expected.count && zip(env, expected).allSatisfy { abs($0 - $1) < 1e-4 },
              "bleed math: envelope frames match the plain loop, also on a slice")
        check(BleedGate.envelope(a[..<10], frame: 40).isEmpty, "bleed math: shorter than a frame gives no envelope")
    }

    /// The AppModel decisions around held work, as pure functions.
    private static func wiringRules() {
        typealias A = AppModel
        check(A.heldSummaryStep(started: true, fileBusy: false) == .keep && A.heldSummaryStep(started: true, fileBusy: true) == .keep,
              "held summary: one that started or still waits stays with the timer")
        check(A.heldSummaryStep(started: false, fileBusy: true) == .drop,
              "held summary: a busy file (refine, summary) is dropped without naming it beside that work")
        check(A.heldSummaryStep(started: false, fileBusy: false) == .dropAndName,
              "held summary: nothing to summarize any more, so it is named from the transcript")

        check(A.mayReleaseLanguageModel(summarizing: false, modelWorkAfterRefine: false, naming: 0, asking: false, deferredLabels: ["x"]),
              "model unload: allowed when nothing uses the model")
        check(!A.mayReleaseLanguageModel(summarizing: true, modelWorkAfterRefine: false, naming: 0, asking: false, deferredLabels: [])
              && !A.mayReleaseLanguageModel(summarizing: false, modelWorkAfterRefine: true, naming: 0, asking: false, deferredLabels: [])
              && !A.mayReleaseLanguageModel(summarizing: false, modelWorkAfterRefine: false, naming: 1, asking: false, deferredLabels: [])
              && !A.mayReleaseLanguageModel(summarizing: false, modelWorkAfterRefine: false, naming: 0, asking: true, deferredLabels: [])
              && !A.mayReleaseLanguageModel(summarizing: false, modelWorkAfterRefine: false, naming: 0, asking: false,
                                            deferredLabels: ["souhrn a.md"])
              && !A.mayReleaseLanguageModel(summarizing: false, modelWorkAfterRefine: false, naming: 0, asking: false,
                                            deferredLabels: ["název a souhrn a.md"]),
              "model unload: a summary, a name, a question or a summary waiting for a recording keeps the model")

        let (m1, m2, a1, a2) = (URL(fileURLWithPath: "/m1.md"), URL(fileURLWithPath: "/m2.md"),
                                URL(fileURLWithPath: "/a1.md"), URL(fileURLWithPath: "/a2.md"))
        check(A.refineQueueIndex(queue: [a1, a2], manual: [], isManual: true) == 0
              && A.refineQueueIndex(queue: [m1, a1, a2], manual: [m1], isManual: true) == 1
              && A.refineQueueIndex(queue: [m1, m2], manual: [m1, m2], isManual: true) == 2,
              "refine queue: one the user asks for goes after the other manual ones, before every automatic one")
        check(A.refineQueueIndex(queue: [m1, a1], manual: [m1], isManual: false) == 2 && A.refineQueueIndex(queue: [], manual: [], isManual: true) == 0,
              "refine queue: an automatic refine goes to the end")
    }

    private static func pressureRules() {
        typealias P = LoadGovernor.Pressure
        check(P(level: 1) == .normal && P(level: 2) == .warning && P(level: 4) == .critical,
              "memory pressure: 1 normal, 2 warning, 4 critical")
        check(P(level: 0) == .normal && P(level: -1) == .normal && P(level: 3) == .warning && P(level: 8) == .critical,
              "memory pressure: unknown or failed reads count as normal, higher values round down")
        check(P.normal.label == "normální" && P.warning.label == "varování" && P.critical.label == "kritický",
              "memory pressure labels are Czech")
        check(LoadGovernor.statusText(pressure: .warning, lowPower: true) == "tlak=varování úspora=ano"
              && LoadGovernor.statusText(pressure: .normal, lowPower: false) == "tlak=normální úspora=ne",
              "the [tep] and [výkon] lines carry pressure and Low Power Mode")
        check(P.normal < P.warning && P.warning < P.critical, "memory pressure levels are ordered")
        let live = LoadGovernor.currentPressure()
        check([P.normal, .warning, .critical].contains(live), "the live memory pressure can be read (\(live.label))")
    }

    private static func governorRules() {
        typealias G = LoadGovernor
        let calm = G.State()
        check(G.startHoldReason(calm) == nil, "governor: a calm Mac starts automatic work at once")
        check(G.startHoldReason(G.State(pressure: .warning)) != nil && G.startHoldReason(G.State(pressure: .critical)) != nil,
              "governor: memory pressure warning or critical holds the start")
        check(G.startHoldReason(G.State(callActive: true)) == "běží hovor", "governor: a call Dictum does not record holds the start")
        check(G.startHoldReason(G.State(lowPower: true)) == "úsporný režim", "governor: Low Power Mode holds the start")
        check(G.startHoldReason(G.State(thermal: .serious)) == nil, "governor: temperature alone does not hold the start")
        check(G.startHoldReason(G.State(calmFor: 30)) == "tlak na paměť se uklidňuje"
              && G.startHoldReason(G.State(calmFor: G.calmNeeded - 1)) != nil
              && G.startHoldReason(G.State(calmFor: G.calmNeeded)) == nil,
              "governor: after memory pressure the start waits for 2 min of calm, not one normal reading")
        check(G.calmNeeded == 120, "governor: the calm period is 2 min")
        let t0 = Date()
        check(G.calmDuration(pressure: .warning, lastHigh: t0, now: t0.addingTimeInterval(500)) == 0
              && G.calmDuration(pressure: .normal, lastHigh: t0, now: t0.addingTimeInterval(90)) == 90
              && G.calmDuration(pressure: .normal, lastHigh: nil, now: t0) == .infinity
              && G.calmDuration(pressure: .normal, lastHigh: t0.addingTimeInterval(5), now: t0) == 0,
              "governor: calm time counts from the last warning reading; none seen means calm")
        check(G.startHoldReason(G.State(pressure: .warning, calmFor: 0)) == "tlak na paměť varování",
              "governor: live pressure is named before the calm period")

        let now = Date()
        check(G.startDecision(calm, waitingSince: now.addingTimeInterval(-100), now: now) == .start,
              "governor: held work starts once the Mac is calm")
        check(G.startDecision(G.State(callActive: true), waitingSince: nil, now: now) == .hold("běží hovor")
              && G.startDecision(G.State(callActive: true), waitingSince: now.addingTimeInterval(-29 * 60), now: now) == .hold("běží hovor"),
              "governor: work waits while the call lasts, up to 30 min")
        check(G.startDecision(G.State(callActive: true), waitingSince: now.addingTimeInterval(-30 * 60), now: now) == .giveUp("běží hovor"),
              "governor: after 30 min of waiting the work runs anyway")
        check(G.maxStartWait == 30 * 60 && G.recheckInterval >= 30 && G.recheckInterval <= 60,
              "governor: rechecked every 30-60 s, at most 30 min of waiting")

        // Between refine units.
        check(G.refinePauseReason(calm) == nil, "refine pause: none on a calm Mac")
        check(G.refinePauseReason(G.State(callActive: true)) != nil, "refine pause: during a call")
        check(G.refinePauseReason(G.State(pressure: .critical)) != nil && G.refinePauseReason(G.State(pressure: .warning)) == nil,
              "refine pause: critical memory pressure pauses, a warning does not")
        check(G.refinePauseReason(G.State(thermal: .serious)) != nil && G.refinePauseReason(G.State(thermal: .critical)) != nil
              && G.refinePauseReason(G.State(thermal: .fair)) == nil,
              "refine pause: a serious or critical temperature pauses, fair does not")
        check(G.refinePauseReason(G.State(lowPower: true)) == nil, "refine pause: Low Power Mode alone does not pause a running refine")
        check(G.refinePauseReason(G.State(calmFor: 0)) == nil, "refine pause: the calm period only gates the start")
        check(G.refinePause(G.State(callActive: true), pausedSoFar: 29 * 60) != nil
              && G.refinePause(G.State(callActive: true), pausedSoFar: 30 * 60) == nil,
              "refine pause: capped at 30 min per refine pass")
        check(G.pauseStep == 15 && G.maxRefinePause == 30 * 60, "refine pause: 15 s steps")
    }

    private static func decodeCapRules() {
        check(Transcriber.sampleLength(seconds: 0.3, limit: 224) == 28, "decode cap: a 0.3 s clip samples at most 28 tokens")
        check(Transcriber.sampleLength(seconds: 5, limit: 224) == 99, "decode cap: 5 s of speech gets 99 tokens")
        check(Transcriber.sampleLength(seconds: 14, limit: 224) == 224 && Transcriber.sampleLength(seconds: 60, limit: 224) == 224,
              "decode cap: never above WhisperKit's limit")
        check(Transcriber.sampleLength(seconds: 0, limit: 224) == 24 && Transcriber.sampleLength(seconds: -1, limit: 224) == 24,
              "decode cap: an empty clip still gets the base")
        check(Transcriber.computeLabel(.cpuAndNeuralEngine) == "CPU+ANE" && Transcriber.computeLabel(.cpuAndGPU) == "CPU+GPU"
              && Transcriber.computeLabel(.cpuOnly) == "CPU" && Transcriber.computeLabel(.all) == "vše",
              "the model line names where each part runs")
    }

    private static func quietPressRules() {
        check(DictationNoise.isQuietPress(rms: 0.0002, seconds: 0.3) && DictationNoise.isQuietPress(rms: 0.0014, seconds: 0.9),
              "quiet press: a short silent press is not transcribed")
        check(!DictationNoise.isQuietPress(rms: 0.0002, seconds: 1.0) && !DictationNoise.isQuietPress(rms: 0.0002, seconds: 3),
              "quiet press: a press of 1 s or more is transcribed even when quiet")
        check(!DictationNoise.isQuietPress(rms: 0.0025, seconds: 0.4) && !DictationNoise.isQuietPress(rms: 0.02, seconds: 0.4),
              "quiet press: a short press with speech level is transcribed (a quick \"Ano\")")
        let silent = [Float](repeating: 0.0005, count: 4_800)
        check(DictationNoise.isQuietPress(rms: DictationNoise.rms(silent), seconds: Double(silent.count) / 16_000),
              "quiet press: works on the clip's own rms")
        check(DictationNoise.quietPressRMS < DictationNoise.silenceRMS, "quiet press threshold stays below the silence level")
    }

    private static func ollamaUnloadRules() {
        let body = OllamaConnector.unloadBody(model: "gemma3:4b")
        check(body["model"] as? String == "gemma3:4b" && body["keep_alive"] as? Int == 0 && body["prompt"] == nil
              && body.count == 2,
              "ollama unload: an empty generate with keep_alive 0")
        check((try? JSONSerialization.data(withJSONObject: body)).flatMap { String(data: $0, encoding: .utf8) }?
                .contains("\"keep_alive\":0") == true,
              "ollama unload: keep_alive is sent as the number 0")
    }
}
