import Foundation
import SwiftUI

/// Loudness of the running recording, for the live level bars.
///
/// The audio sources compute one RMS per buffer they have already resampled (no extra taps, no copies) and keep it
/// with the time it arrived. The bars read it on their own timeline, at most `LevelBars.defaultFPS` times a second,
/// so nothing is published and the rest of the window is not redrawn.
enum LevelMeter {
    /// Quieter than this (dBFS) draws as silence; Notetaker's speech threshold (RMS 0.005) is about −46 dB.
    static let floorDB: Float = -50
    /// This loud (dBFS) fills a bar. Normal speech at a MacBook microphone is roughly −35 to −20 dB.
    static let ceilingDB: Float = -14
    /// Below this normalized level the bars show the idle shimmer instead of the sound.
    static let silence: Float = 0.04
    /// A source that delivered nothing for this long counts as silent (a stalled stream must not freeze the bars high).
    static let staleAfter: TimeInterval = 0.4
    /// Lowest bar height (fraction of the bar area), also the base of the idle shimmer.
    static let idleHeight: Float = 0.16
    /// How far the idle shimmer lifts a bar above `idleHeight`.
    static let idleShimmer: Float = 0.12

    /// Root mean square of the samples; 0 for none.
    static func rms(_ samples: UnsafeBufferPointer<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for sample in samples { sum += sample * sample }
        return (sum / Float(samples.count)).squareRoot()
    }

    static func rms(_ samples: [Float]) -> Float {
        samples.withUnsafeBufferPointer { rms($0) }
    }

    /// RMS mapped to 0...1 on a dB scale between `floorDB` and `ceilingDB`.
    static func normalized(rms: Float) -> Float {
        guard rms > 0, rms.isFinite else { return 0 }
        let db = 20 * log10(rms)
        return min(1, max(0, (db - floorDB) / (ceilingDB - floorDB)))
    }

    /// Normalized level of a piece of audio.
    static func level(of samples: [Float]) -> Float {
        normalized(rms: rms(samples))
    }

    /// One step of the displayed level towards the measured one: it rises fast (a syllable shows at once) and falls
    /// slowly, so the bars move smoothly at 15 updates a second instead of flickering.
    static func smooth(_ current: Float, toward target: Float) -> Float {
        let rate: Float = target > current ? 0.65 : 0.28
        return current + (target - current) * rate
    }

    /// The level of a source as it is now: its last value, or silence when it is older than `staleAfter`.
    static func current(level: Float, at time: TimeInterval, now: TimeInterval) -> Float {
        now - time > staleAfter ? 0 : level
    }

    /// Height (0...1) of bar `index` of `count`. The newest level is in the middle and older levels move outward,
    /// so speech ripples from the centre while every bar stays in place. `level` is the level `age` ticks ago for
    /// this bar (see `age(index:count:)`). Silence leaves a low shimmer that travels along the row; with Reduce
    /// Motion (`animated` false) the silent row is still.
    static func barHeight(index: Int, count: Int, level: Float, time: Double, animated: Bool) -> Float {
        let idle = idleHeight + (animated ? idleShimmer * Float(0.5 + 0.5 * sin(time * 2.6 - Double(index) * 0.55)) : 0)
        guard level >= silence else { return idle }
        // Lower towards the ends of the row, so a loud moment looks like a wave rather than a flat block.
        let middle = Float(count - 1) / 2
        let distance = middle > 0 ? abs(Float(index) - middle) / middle : 0
        let envelope = 1 - 0.45 * distance * distance
        // A little per-bar variation keeps neighbouring bars from looking identical.
        let wobble: Float = animated ? 0.88 + 0.12 * Float(sin(Double(index) * 1.7 + time * 9)) : 1
        return min(1, max(idle, level * envelope * wobble))
    }

    /// Points a bar of height `value` (0...1, see `barHeight`) is drawn: a bar at rest (`idleHeight`) is `idleAspect`
    /// times its width, a full bar fills `area`, linear in between. So the idle shimmer shows on top of the resting
    /// shape whatever the row's size, and a bar is never shorter than it is wide.
    static func drawnHeight(_ value: Float, barWidth: CGFloat, area: CGFloat, idleAspect: CGFloat) -> CGFloat {
        let rest = min(area, barWidth * max(1, idleAspect))
        let above = max(0, CGFloat(value - idleHeight) / CGFloat(1 - idleHeight))
        return min(area, rest + (area - rest) * above)
    }

    /// How many ticks old the level shown by bar `index` is: 0 in the middle, growing towards both ends.
    static func age(index: Int, count: Int) -> Int {
        let middle = Double(count - 1) / 2
        return Int(abs(Double(index) - middle).rounded(.down))
    }

    /// Bar heights for a row with `history[age]` as the level `age` ticks ago (newest first). For tests and renders;
    /// the bars themselves compute each height in place and allocate nothing per frame.
    static func barHeights(history: [Float], count: Int, time: Double, animated: Bool) -> [Float] {
        (0..<count).map { index in
            let age = age(index: index, count: count)
            return barHeight(index: index, count: count, level: age < history.count ? history[age] : 0,
                             time: time, animated: animated)
        }
    }
}

/// The last levels shown by one bar row, newest first, in a fixed ring (no allocation after init). An ObservableObject
/// only so a view can own it (`@StateObject`; `@State` does not compile with this toolchain). It publishes nothing:
/// the bars redraw on their timeline, not when it changes.
@MainActor
final class LevelHistory: ObservableObject {
    private var values: [Float]
    private var head = 0
    private var shown: Float = 0
    private var lastTick: TimeInterval = 0

    /// Level updates taken by all rows since launch (the render harness reports it with the CPU measurement).
    static var ticks = 0

    init(depth: Int) {
        values = [Float](repeating: 0, count: max(1, depth))
    }

    /// Takes the measured level once per frame interval; extra body evaluations within the interval change nothing.
    func tick(at time: TimeInterval, level: Float, interval: TimeInterval) {
        guard time - lastTick >= interval * 0.9 else { return }
        lastTick = time
        Self.ticks &+= 1
        shown = LevelMeter.smooth(shown, toward: level)
        head = (head + values.count - 1) % values.count
        values[head] = shown
    }

    /// The level `age` ticks ago; 0 before anything was heard.
    func level(age: Int) -> Float {
        guard age >= 0, age < values.count else { return 0 }
        return values[(head + age) % values.count]
    }
}

/// Live level bars of the running recording, drawn with one Canvas. `level` is read once per frame (at most `fps`
/// times a second) and should be cheap: it returns the stored RMS of the last buffers. With `previewHistory` set
/// (renders) the bars draw that history, still, and the timeline is paused.
struct LevelBars: View {
    static let defaultFPS: Double = 15
    /// Render harness only: every LevelBars draws this level history (newest first), still.
    @MainActor static var previewHistory: [Float]?

    var bars: Int = 20
    var color: Color = Theme.live
    /// Bar width relative to the gap after it: 1.4 = bars a bit wider than the gaps.
    var barToGap: CGFloat = 1.4
    var fps: Double = LevelBars.defaultFPS
    /// Height of a bar at rest relative to its width. A short row (5 bars or fewer) keeps upright pills in silence,
    /// so it still reads as a level meter and not as "•••"; a long row rests on round dots.
    var idleAspect: CGFloat
    let level: @MainActor () -> Float

    @StateObject private var history: LevelHistory
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(bars: Int = 20, color: Color = Theme.live, barToGap: CGFloat = 1.4, fps: Double = LevelBars.defaultFPS,
         idleAspect: CGFloat? = nil, level: @escaping @MainActor () -> Float) {
        self.bars = max(1, bars)
        self.idleAspect = idleAspect ?? (bars <= 5 ? 2.2 : 1)
        self.color = color
        self.barToGap = barToGap
        self.fps = fps
        self.level = level
        _history = StateObject(wrappedValue: LevelHistory(depth: max(1, bars) / 2 + 1))
    }

    var body: some View {
        let frozen = Self.previewHistory
        TimelineView(.animation(minimumInterval: 1 / fps, paused: frozen != nil)) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            let animated = !reduceMotion
            let _ = frozen == nil ? history.tick(at: time, level: level(), interval: 1 / fps) : ()
            Canvas { ctx, size in
                let count = bars
                // Bar width from the space there is, never negative (the old card drew nothing when 26 bars with
                // 7 pt gaps did not fit its column).
                let unit = size.width / (CGFloat(count) * barToGap + CGFloat(count - 1))
                let barWidth = max(1, unit * barToGap)
                let gap = count > 1 ? max(0, (size.width - barWidth * CGFloat(count)) / CGFloat(count - 1)) : 0
                var path = Path()
                for index in 0..<count {
                    let age = LevelMeter.age(index: index, count: count)
                    let level = frozen.map { age < $0.count ? $0[age] : 0 } ?? history.level(age: age)
                    let value = LevelMeter.barHeight(index: index, count: count, level: level,
                                                     time: frozen == nil ? time : 1, animated: animated)
                    let height = LevelMeter.drawnHeight(value, barWidth: barWidth, area: size.height,
                                                        idleAspect: idleAspect)
                    let rect = CGRect(x: CGFloat(index) * (barWidth + gap), y: (size.height - height) / 2,
                                      width: barWidth, height: height)
                    path.addRoundedRect(in: rect, cornerSize: CGSize(width: barWidth / 2, height: barWidth / 2))
                }
                ctx.fill(path, with: .color(color))
            }
        }
        .accessibilityHidden(true)
    }
}
