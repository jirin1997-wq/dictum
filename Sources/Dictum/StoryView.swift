import SwiftUI

/// "Příběh": year-in-numbers style slides, one big number per screen.
/// Structure only (full-bleed slides, huge numbers, skewed block). Palette and font are Dictum's own.
struct StoryView: View {
    @ObservedObject var usage: UsageStore
    @AppStorage("storySlide") private var index = 0

    /// Dark green #0E3A2F. Fixed on purpose: the slides stay dark green in both appearances, so white text reads well.
    static let emerald = Color(red: 0.055, green: 0.227, blue: 0.184)

    private struct Slide {
        let label: String
        let value: String
        let unit: String
        let detail: String
    }

    private var slides: [Slide] {
        let minutes = usage.totalMeetingSeconds / 60
        let top = usage.topApps(limit: 1).first
        let share = top.map { Int((Double($0.words) / Double(max(usage.totalWords, 1)) * 100).rounded()) } ?? 0
        return [
            Slide(label: L10n.t("Nadiktoval(a) jsi"), value: "\(usage.totalWords)", unit: L10n.t("slov"),
                  detail: "\(usage.totalDictations) \(L10n.t("diktování"))"),
            Slide(label: L10n.t("Tempo"), value: usage.wordsPerMinute.map { "\($0)" } ?? "–", unit: L10n.t("slov za minutu"),
                  detail: L10n.t("Průměr přes všechna diktování")),
            Slide(label: L10n.t("Série"), value: "\(usage.currentStreak)", unit: L10n.t("dní v řadě"),
                  detail: "\(L10n.t("Nejdelší série")): \(usage.longestStreak) \(L10n.t("dní"))"),
            Slide(label: L10n.t("Nejvíc diktuješ v"), value: top?.name ?? "–", unit: "\(share) %",
                  detail: L10n.t("Podíl na všech nadiktovaných slovech")),
            Slide(label: L10n.t("Schůzky"), value: minutes >= 60 ? "\(minutes / 60) h" : "\(minutes) min",
                  unit: L10n.t("nahráno"), detail: L10n.t("Celkem na schůzkách")),
            Slide(label: L10n.t("Naučil jsem se"), value: "\(Corrections.all.count)", unit: L10n.t("oprav"),
                  detail: L10n.t("Záměny ve slovníku"))
        ]
    }

    var body: some View {
        let all = slides
        let current = min(max(index, 0), all.count - 1)
        let slide = all[current]

        ZStack {
            StoryView.emerald
            VStack(alignment: .leading, spacing: 0) {
                progressBar(count: all.count, current: current)
                    .padding(.horizontal, 28)
                    .padding(.top, 20)

                Spacer(minLength: 0)

                VStack(alignment: .leading, spacing: 18) {
                    Text(slide.label)
                        .font(.fig(24, .medium))
                        .foregroundStyle(.white.opacity(0.85))

                    Text(slide.value)
                        .font(.fig(120, .black))
                        .foregroundStyle(StoryView.emerald)
                        .lineLimit(1)
                        .minimumScaleFactor(0.3)
                        .padding(.horizontal, 26)
                        .padding(.vertical, 2)
                        .background(
                            Rectangle()
                                .fill(.white)
                                .transformEffect(CGAffineTransform(a: 1, b: 0, c: -0.14, d: 1, tx: 0, ty: 0))
                        )

                    Text(slide.unit)
                        .font(.fig(28, .semibold))
                        .foregroundStyle(.white)

                    Text(slide.detail)
                        .font(.fig(16))
                        .foregroundStyle(.white.opacity(0.7))
                }
                .padding(.horizontal, 40)

                Spacer(minLength: 0)

                HStack {
                    navButton("chevron.left", enabled: current > 0) { go(current - 1, count: all.count) }
                    Spacer()
                    Text("\(current + 1) / \(all.count)")
                        .font(.fig(13, .medium))
                        .foregroundStyle(.white.opacity(0.7))
                    Spacer()
                    navButton("chevron.right", enabled: current < all.count - 1) { go(current + 1, count: all.count) }
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 22)
            }
        }
        .foregroundStyle(.white)
        .focusable()
        .focusEffectDisabled()
        // Arrow keys step through the slides. Click the slide once to give it keyboard focus.
        .onKeyPress(.leftArrow) {
            go(current - 1, count: all.count)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            go(current + 1, count: all.count)
            return .handled
        }
    }

    private func go(_ target: Int, count: Int) {
        index = min(max(target, 0), count - 1)
    }

    private func progressBar(count: Int, current: Int) -> some View {
        HStack(spacing: 6) {
            ForEach(0..<count, id: \.self) { i in
                Capsule()
                    .fill(i <= current ? Color.white : Color.white.opacity(0.25))
                    .frame(height: 4)
            }
        }
    }

    private func navButton(_ symbol: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(Circle().fill(.white.opacity(0.14)))
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.3)
        .disabled(!enabled)
    }
}
