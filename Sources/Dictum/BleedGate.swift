import Accelerate
import Foundation

/// Loudspeaker bleed: with speakers instead of headphones the microphone hears the other side of the call a
/// fraction of a second after the system channel has it.
///
/// Measured on the saved meetings (audit 2026-11-23): in every call with system audio the mic copy follows the
/// system channel with an envelope correlation of 0.80–0.97, at a steady lag of 0.14–0.44 s (up to 33 s where
/// system audio was lost during the call, 2026-11-19 13:30) and at about the same level (mic − system −4…+5 dB).
/// The user's own lines correlate 0.15–0.35 and are 6 dB or more above the bleed level. 85–97 % of the
/// "Osoba N" lines of those calls were such copies.
///
/// Audio that is only the loudspeakers is nobody at the microphone: it is silenced before speaker clustering
/// and not transcribed. Double talk (the user over the call) is louder than the bleed and stays.
enum BleedGate {
    // Measured on the saved meetings 2026-11-23 (audit): 13-43 96 % of the mic, 18_09-30 73 %, 19_13-30 79 % (lag up to 33 s), rooms 0 %.
    /// Envelope frame: 20 ms.
    static let frame = 320
    /// Coarse frame of the lag map: 100 ms.
    static let coarseFrame = 1_600
    /// Lag map search: ±40 s (system audio lost during a capture restart shifts the channels by tens of seconds).
    static let coarseSearch = 400
    /// Fine search around the local lag: ±0.3 s in 20 ms frames.
    static let fineSearch = 15
    /// Decision block: 0.5 s, judged on a 2 s window around it.
    static let block = 8_000
    static let window = 32_000
    /// Envelope correlation at which the mic is a copy of the system channel.
    static let minCorrelation: Float = 0.75
    /// Correlation of stretches used to learn the bleed level.
    static let referenceCorrelation: Float = 0.85
    /// The mic may be this much above the bleed level and still be only the loudspeakers.
    static let ownSpeechMarginDB: Float = 6
    /// System quieter than this plays nothing that could bleed.
    static let quietDB: Float = -50

    struct LagPoint: Equatable {
        /// Mic sample at the middle of the measured window.
        let sample: Int
        /// System index = mic index + lag (negative: the system channel has the sound earlier in the file).
        let lag: Int
    }

    struct Analysis {
        /// One flag per 0.5 s block of the mic: true where it is only the loudspeakers.
        let mask: [Bool]
        let lags: [LagPoint]
        /// Typical mic level minus system level of bleed (dB), nil when the recording has no bleed.
        let gainDB: Float?
    }

    // MARK: - Pure helpers

    /// Log RMS per frame (floor 1e-4, about −80 dBFS).
    static func envelope(_ samples: ArraySlice<Float>, frame: Int) -> [Float] {
        let count = samples.count / frame
        guard count > 0 else { return [] }
        var out = [Float](repeating: 0, count: count)
        // vDSP instead of scalar loops: this runs over whole meetings, several times per sample (21 s for a 26 min
        // meeting on 2026-12-11).
        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            for i in 0..<count {
                var meanSquare: Float = 0
                vDSP_measqv(base + i * frame, 1, &meanSquare, vDSP_Length(frame))
                out[i] = Foundation.log(meanSquare.squareRoot() + 1e-4)
            }
        }
        return out
    }

    /// Pearson correlation of two series over their common length; −1 when either is flat or too short.
    static func pearson(_ a: ArraySlice<Float>, _ b: ArraySlice<Float>) -> Float {
        let n = min(a.count, b.count)
        guard n >= 10 else { return -1 }
        // Centred copies on the stack, then vDSP sums: the same arithmetic as a two-pass loop, so a flat series
        // still reads aa ≈ 0 (a one-pass sum-of-squares formula would not, through cancellation).
        var ab: Float = 0, aa: Float = 0, bb: Float = 0
        let length = vDSP_Length(n)
        a.withUnsafeBufferPointer { pa in
            b.withUnsafeBufferPointer { pb in
                guard let a0 = pa.baseAddress, let b0 = pb.baseAddress else { return }
                withUnsafeTemporaryAllocation(of: Float.self, capacity: 2 * n) { scratch in
                    guard let x = scratch.baseAddress else { return }
                    let y = x + n
                    var meanA: Float = 0, meanB: Float = 0
                    vDSP_meanv(a0, 1, &meanA, length)
                    vDSP_meanv(b0, 1, &meanB, length)
                    var negA = -meanA, negB = -meanB
                    vDSP_vsadd(a0, 1, &negA, x, 1, length)
                    vDSP_vsadd(b0, 1, &negB, y, 1, length)
                    vDSP_dotpr(x, 1, y, 1, &ab, length)
                    vDSP_svesq(x, 1, &aa, length)
                    vDSP_svesq(y, 1, &bb, length)
                }
            }
        }
        guard aa > 1e-4, bb > 1e-4 else { return -1 }
        return ab / (aa * bb).squareRoot()
    }

    static func decibels(_ samples: ArraySlice<Float>) -> Float {
        guard !samples.isEmpty else { return -120 }
        var meanSquare: Float = 0
        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            vDSP_measqv(base, 1, &meanSquare, vDSP_Length(buffer.count))
        }
        return 20 * Foundation.log10(meanSquare.squareRoot() + 1e-6)
    }

    /// Where the system channel sits against the mic, every 30 s (20 s windows, 100 ms envelopes, ±40 s).
    /// Only windows with a clear match (≥ 0.7) give a point; a recording without bleed gives none.
    static func lagMap(mic: [Float], system: [Float]) -> [LagPoint] {
        let m = envelope(mic[...], frame: coarseFrame)
        let s = envelope(system[...], frame: coarseFrame)
        let span = 200, step = 150
        var points: [LagPoint] = []
        var start = 0
        while start + span <= m.count {
            var best: (score: Float, lag: Int) = (-1, 0)
            for lag in -coarseSearch...coarseSearch {
                // The part of the window that has system audio at this lag; at least half of it.
                let low = max(start, -lag), high = min(start + span, s.count - lag)
                guard high - low >= span / 2 else { continue }
                let score = pearson(m[low..<high], s[(low + lag)..<(high + lag)])
                if score > best.score { best = (score, lag) }
            }
            if best.score >= 0.7 {
                points.append(LagPoint(sample: (start + span / 2) * coarseFrame, lag: best.lag * coarseFrame))
            }
            start += step
        }
        return points
    }

    /// Lag at a mic position: the nearest point of the map; nil when the map is empty.
    static func lag(at sample: Int, in map: [LagPoint]) -> Int? {
        map.min { abs($0.sample - sample) < abs($1.sample - sample) }?.lag
    }

    /// Correlation, mic level and system level of one 2 s window, at the best lag within ±0.3 s of `lag`.
    static func measure(mic: [Float], system: [Float], micEnvelope: [Float], systemEnvelope: [Float],
                        center: Int, lag: Int) -> (correlation: Float, micDB: Float, systemDB: Float) {
        let half = window / 2
        let micStart = max(0, center - half), micEnd = min(mic.count, center + half)
        guard micEnd - micStart >= window / 2 else { return (-1, -120, -120) }
        let first = micStart / frame, last = micEnd / frame
        guard last <= micEnvelope.count else { return (-1, -120, -120) }
        let reference = micEnvelope[first..<last]
        var best: (score: Float, offset: Int) = (-1, 0)
        let base = (micStart + lag) / frame
        for shift in -fineSearch...fineSearch {
            let from = base + shift, to = from + (last - first)
            guard from >= 0, to <= systemEnvelope.count else { continue }
            let score = pearson(reference, systemEnvelope[from..<to])
            if score > best.score { best = (score, shift) }
        }
        let systemStart = micStart + lag + best.offset * frame
        let systemEnd = systemStart + (micEnd - micStart)
        guard systemStart >= 0, systemEnd <= system.count else { return (best.score, decibels(mic[micStart..<micEnd]), -120) }
        return (best.score, decibels(mic[micStart..<micEnd]), decibels(system[systemStart..<systemEnd]))
    }

    /// The whole mic against the whole system channel.
    static func analyse(mic: [Float], system: [Float]) -> Analysis {
        let blocks = mic.count / block
        let lags = lagMap(mic: mic, system: system)
        guard blocks > 0, !lags.isEmpty else { return Analysis(mask: [Bool](repeating: false, count: blocks), lags: lags, gainDB: nil) }
        let micEnvelope = envelope(mic[...], frame: frame)
        let systemEnvelope = envelope(system[...], frame: frame)
        var measured: [(correlation: Float, micDB: Float, systemDB: Float)] = []
        measured.reserveCapacity(blocks)
        for index in 0..<blocks {
            let center = index * block + block / 2
            let lag = Self.lag(at: center, in: lags) ?? 0
            measured.append(measure(mic: mic, system: system, micEnvelope: micEnvelope, systemEnvelope: systemEnvelope,
                                    center: center, lag: lag))
        }
        let gain = bleedGain(measured)
        return Analysis(mask: measured.map { isBleed($0, gainDB: gain) }, lags: lags, gainDB: gain)
    }

    /// Median mic − system level over windows that certainly are bleed; nil without any.
    static func bleedGain(_ measured: [(correlation: Float, micDB: Float, systemDB: Float)]) -> Float? {
        let reference = measured
            .filter { $0.correlation >= referenceCorrelation && $0.systemDB > quietDB + 5 }
            .map { $0.micDB - $0.systemDB }
            .sorted()
        guard reference.count >= 3 else { return nil }
        return reference[reference.count / 2]
    }

    /// One window: the mic follows a sounding system channel and is not louder than bleed.
    static func isBleed(_ m: (correlation: Float, micDB: Float, systemDB: Float), gainDB: Float?) -> Bool {
        guard let gainDB, m.correlation >= minCorrelation, m.systemDB > quietDB else { return false }
        return m.micDB - m.systemDB <= gainDB + ownSpeechMarginDB
    }

    /// Share of `range` (mic samples) that is bleed.
    static func share(of range: Range<Int>, in mask: [Bool]) -> Double {
        let first = range.lowerBound / block, last = max(first + 1, (range.upperBound + block - 1) / block)
        let slice = (first..<min(last, mask.count))
        guard !slice.isEmpty else { return 0 }
        return Double(slice.filter { mask[$0] }.count) / Double(slice.count)
    }

    /// The mic with its bleed blocks set to silence, for speaker clustering.
    static func silenced(_ mic: [Float], mask: [Bool]) -> [Float] {
        var out = mic
        silence(&out, mask: mask)
        return out
    }

    /// Sets the bleed blocks of `mic` to silence in place.
    static func silence(_ mic: inout [Float], mask: [Bool]) {
        for (index, bleed) in mask.enumerated() where bleed {
            let start = index * block, end = min(mic.count, start + block)
            guard start < end else { continue }
            for i in start..<end { mic[i] = 0 }
        }
    }

    /// Live: the 0.5 s blocks of one microphone chunk that are only the loudspeakers. `start` is the chunk's first
    /// sample in the session, `system` the session's system audio on the same timeline. One lag for the chunk
    /// (the mic hears the call up to 1 s late), then every block as in `analyse`. Also returns mic − system levels
    /// of sure bleed, from which the caller learns the bleed level of this meeting (`gainDB`; nil gates nothing).
    static func liveMask(chunk: [Float], system: [Float], start: Int, gainDB: Float?) -> (mask: [Bool], reference: [Float]) {
        let blocks = chunk.count / block
        let none = (mask: [Bool](repeating: false, count: blocks), reference: [Float]())
        let from = max(0, start - 16_000), to = min(system.count, start + chunk.count + 3_200)
        guard blocks > 0, to - from >= chunk.count / 2 else { return none }
        let region = Array(system[from..<to])
        let micEnvelope = envelope(chunk[...], frame: frame)
        let systemEnvelope = envelope(region[...], frame: frame)
        let origin = (start - from) / frame
        var best: (score: Float, shift: Int) = (-1, 0)
        for shift in -50...10 {
            let at = origin + shift
            guard at >= 0, at + micEnvelope.count <= systemEnvelope.count else { continue }
            let score = pearson(micEnvelope[...], systemEnvelope[at..<(at + micEnvelope.count)])
            if score > best.score { best = (score, shift) }
        }
        guard best.score >= 0.5 else { return none }
        let lag = start - from + best.shift * frame   // region index = chunk index + lag
        var measured: [(correlation: Float, micDB: Float, systemDB: Float)] = []
        for index in 0..<blocks {
            measured.append(measure(mic: chunk, system: region, micEnvelope: micEnvelope, systemEnvelope: systemEnvelope,
                                    center: index * block + block / 2, lag: lag))
        }
        let reference = measured.filter { $0.correlation >= referenceCorrelation && $0.systemDB > quietDB + 5 }
            .map { $0.micDB - $0.systemDB }
        return (measured.map { isBleed($0, gainDB: gainDB) }, reference)
    }

    /// Bleed level from the learned mic − system levels: their median once there are three.
    static func liveGain(_ reference: [Float]) -> Float? {
        reference.count < 3 ? nil : reference.sorted()[reference.count / 2]
    }
}
