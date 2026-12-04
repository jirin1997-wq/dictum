import SwiftUI

/// The Overview's meetings tab: how many meetings, how long, how much the user speaks, with whom, on which days,
/// and the longest and most frequent meeting. Draws only what `MeetingStats` holds, so the render harness can
/// show it with sample numbers. `open` shows a meeting in the Meetings section; nil hides the buttons.
struct MeetingInsightsPage: View {
    let stats: MeetingStats?
    var open: ((URL) -> Void)?
    var now = Date()

    private let weeks = 12

    var body: some View {
        if let stats {
            if stats.count == 0 {
                emptyState
            } else {
                content(stats)
            }
        } else {
            OverviewKit.card {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(L10n.t("Počítám statistiky schůzek…"))
                        .font(.fig(13))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(height: 120)
        }
    }

    private func content(_ stats: MeetingStats) -> some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 22) {
                countCard(stats).frame(maxWidth: .infinity)
                timeCard(stats).frame(maxWidth: .infinity)
                shareCard(stats).frame(maxWidth: .infinity)
            }
            .frame(height: 250)

            HStack(alignment: .top, spacing: 22) {
                peopleCard(stats).frame(maxWidth: .infinity, maxHeight: .infinity)
                daysCard(stats).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(height: 380)

            HStack(alignment: .top, spacing: 22) {
                weekdayCard(stats).frame(maxWidth: .infinity, maxHeight: .infinity)
                longestCard(stats).frame(maxWidth: .infinity, maxHeight: .infinity)
                seriesCard(stats).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(height: 230)
        }
    }

    // MARK: - Top cards

    /// Number of meetings with a 7-day badge (up when the week beats the one before), people met, and the week.
    private func countCard(_ stats: MeetingStats) -> some View {
        let up = stats.lastWeekCount >= stats.previousWeekCount
        let badge = OverviewKit.badge("\(stats.lastWeekCount) \(L10n.t("za 7 dní"))", icon: up ? "arrow.up.right" : "arrow.down.right")
            .help(L10n.f("Předchozích 7 dní: %d", stats.previousWeekCount))
        return OverviewKit.card {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top) {
                    OverviewKit.bigNumber("\(stats.count)", caption: Self.pluralWord(stats.count, "schůzka", "schůzky", "schůzek")).fixedSize()
                    Spacer(minLength: 8)
                    badge
                }
                VStack(alignment: .leading, spacing: 8) {
                    OverviewKit.bigNumber("\(stats.count)", caption: Self.pluralWord(stats.count, "schůzka", "schůzky", "schůzek")).fixedSize()
                    badge
                }
            }
            Spacer(minLength: 0)
            OverviewKit.row("\(Self.plural(stats.peopleCount, "člověk", "lidé", "lidí")) \(L10n.t("ve schůzkách"))", icon: "person.2")
                .help(L10n.t("Pojmenovaní mluvčí a účastníci z Teams, bez tebe a bez obecných štítků (Osoba, Host, Ostatní)."))
            Divider()
            VStack(alignment: .leading, spacing: 2) {
                Label(L10n.t("Posledních 7 dní"), systemImage: "calendar")
                    .font(.fig(13))
                    .foregroundStyle(.secondary)
                Text("\(Self.meetingCount(stats.lastWeekCount)) · \(Self.duration(stats.lastWeekSeconds))")
                    .font(.fig(15, .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
    }

    /// Recorded time, then the average and the longest meeting.
    private func timeCard(_ stats: MeetingStats) -> some View {
        OverviewKit.card {
            OverviewKit.bigNumber(Self.compactDuration(stats.totalSeconds), caption: L10n.t("Nahraný čas"))
                .layoutPriority(1)
            Divider()
            valueRow(L10n.t("Průměrná schůzka"), Self.duration(stats.averageSeconds))
            valueRow(L10n.t("Nejdelší schůzka"), Self.duration(stats.longest?.duration ?? 0))
            if let day = stats.busiestDay {
                valueRow(L10n.t("Nejvíc za den"), Self.meetingCount(day.count))
            }
            Spacer(minLength: 0)
        }
    }

    /// The user's share of the speech, as the words-per-minute gauge. Without any speaker times there is no
    /// share to draw, so a note says when it appears instead of an empty gauge and "0 min".
    private func shareCard(_ stats: MeetingStats) -> some View {
        OverviewKit.card {
            OverviewKit.bigNumber(stats.myShare.map { "\(Int(($0 * 100).rounded())) %" } ?? "–", caption: L10n.t("Kolik mluvíš ty"))
            Spacer(minLength: 0)
            if let share = stats.myShare {
                shareGauge(stats, share: share)
            } else {
                Text(L10n.t("Podíl se ukáže u schůzek s rozpoznanými mluvčími."))
                    .font(.fig(13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
        }
        .help(L10n.t("Podíl řádků přepisu pod mluvčím Já na veškeré řeči ve schůzkách, podle časů v přepisu."))
    }

    private func shareGauge(_ stats: MeetingStats, share: Double) -> some View {
        VStack(spacing: 6) {
            ZStack {
                GaugeArc(fraction: 1)
                    .stroke(Theme.accentDeep.opacity(0.14), style: StrokeStyle(lineWidth: 14, lineCap: .round))
                GaugeArc(fraction: share)
                    .stroke(Theme.accentDeep, style: StrokeStyle(lineWidth: 14, lineCap: .round))
            }
            .aspectRatio(2, contentMode: .fit)
            .padding(.horizontal, 16)
            Text(Self.duration(stats.mySeconds))
                .font(.fig(24, .bold))
                .contentTransition(.numericText())
            Text(L10n.f("mluvíš ty, z %@ řeči celkem", Self.duration(stats.speakingSeconds)))
                .font(.fig(11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - People and days

    /// People met most often: meetings together in the bar, name and their speaking time beside it.
    private func peopleCard(_ stats: MeetingStats) -> some View {
        let top = max(stats.people.first?.meetings ?? 1, 1)
        return OverviewKit.card {
            OverviewKit.cardHeader(L10n.t("S kým nejčastěji"), caption: "\(L10n.t("Celkem lidí")) | \(stats.peopleCount)")
                .padding(.bottom, 6)
            if stats.people.isEmpty {
                Text(L10n.t("Zatím žádní pojmenovaní lidé. Pojmenuj mluvčí ve schůzce a objeví se tady."))
                    .font(.fig(13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            } else {
                VStack(spacing: 14) {
                    ForEach(Array(stats.people.enumerated()), id: \.offset) { index, person in
                        let share = Double(person.meetings) / Double(top)
                        HStack(spacing: 14) {
                            Image(systemName: "person")
                                .font(.system(size: 15))
                                .foregroundStyle(.secondary)
                                .frame(width: 22)
                            GeometryReader { geo in
                                HStack(spacing: 0) {
                                    Text("\(person.meetings)×")
                                        .font(.fig(12, .semibold))
                                        .foregroundStyle(index < 2 ? Self.onDarkBar : Theme.accentDeep)
                                        .frame(width: max(50, geo.size.width * 0.5 * share), height: 32)
                                        .background(
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .fill(OverviewKit.barFill(index))
                                        )
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(person.name.uppercased())
                                            .font(.fig(11, .semibold))
                                            .tracking(0.6)
                                            .foregroundStyle(.secondary)
                                        Text(person.seconds > 0
                                             ? L10n.f("%@ mluvení", Self.duration(person.seconds))
                                             : L10n.t("jen v seznamu účastníků"))
                                            .font(.fig(11))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                                    .padding(.leading, 14)
                                    Spacer(minLength: 0)
                                }
                            }
                            .frame(height: 32)
                        }
                        .help(L10n.f("%@ spolu", Self.meetingCount(person.meetings)))
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }

    /// Meeting days on the twelve-week grid, shaded by recorded minutes. The count and the busiest day cover
    /// exactly the days the grid draws, from its first Monday on.
    private func daysCard(_ stats: MeetingStats) -> some View {
        let sinceKey = HeatCalendar.keyFormatter.string(from: HeatCalendar.gridStart(now: now, weeks: weeks))
        let recentDays = stats.dayCounts.keys.filter { $0 >= sinceKey }.count
        let busiest = stats.busiestDay(since: sinceKey).map {
            "\(L10n.t("Nejnabitější den")) | \($0.date.formatted(.dateTime.day().month(.defaultDigits).locale(Self.locale)))"
        } ?? ""
        return OverviewKit.card {
            OverviewKit.cardHeader("\(Self.plural(recentDays, "den", "dny", "dní")) \(L10n.t("se schůzkou"))", caption: busiest)
            HeatCalendar(
                weeks: weeks,
                score: { key in Int(((stats.daySeconds[key] ?? 0) / 60).rounded(.up)) },
                help: { key in
                    let count = stats.dayCounts[key] ?? 0
                    return count == 0 ? key : "\(key): \(Self.meetingCount(count)), \(Self.duration(stats.daySeconds[key] ?? 0))"
                },
                now: now
            )
            OverviewKit.legend
        }
    }

    // MARK: - Bottom cards

    /// Recorded hours per weekday as columns over the days card's twelve weeks; the weekday with the most time is the
    /// darkest. Each bar says its hours; the meetings and the days with a meeting are in its tooltip.
    private func weekdayCard(_ stats: MeetingStats) -> some View {
        let labels = [L10n.t("Po"), L10n.t("Út"), L10n.t("St"), L10n.t("Čt"), L10n.t("Pá"), L10n.t("So"), L10n.t("Ne")]
        let names = [L10n.t("pondělí"), L10n.t("úterý"), L10n.t("středa"), L10n.t("čtvrtek"), L10n.t("pátek"), L10n.t("sobota"), L10n.t("neděle")]
        let sinceKey = HeatCalendar.keyFormatter.string(from: HeatCalendar.gridStart(now: now, weeks: weeks))
        let totals = stats.weekdayTotals(since: sinceKey)
        let peak = max(totals.map(\.seconds).max() ?? 0, 1)
        let order = totals.indices.sorted { (totals[$0].seconds, $1) > (totals[$1].seconds, $0) }
        return OverviewKit.card {
            OverviewKit.cardHeader(MeetingStats.busiestWeekday(totals).map { names[$0].capitalized(with: Self.locale) } ?? "–",
                                   caption: L10n.f("Nejvíc času na schůzkách · %d týdnů", weeks))
            GeometryReader { geo in
                let barHeight = max(geo.size.height - 34, 10)
                HStack(alignment: .bottom, spacing: 8) {
                    ForEach(0..<7, id: \.self) { day in
                        let total = totals[day]
                        let rank = order.firstIndex(of: day) ?? 6
                        VStack(spacing: 5) {
                            Text(total.count > 0 ? Self.barHours(total.seconds) : "")
                                .font(.fig(11, .semibold))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                                .frame(height: 12)
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(total.count > 0 ? OverviewKit.barFill(min(rank, 4)) : Color.secondary.opacity(0.16))
                                .frame(height: total.count > 0 ? max(6, barHeight * CGFloat(total.seconds / peak)) : 4)
                            Text(labels[day])
                                .font(.fig(11))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .help(total.count > 0
                              ? "\(names[day].capitalized(with: Self.locale)): \(Self.meetingCount(total.count)) · \(Self.duration(total.seconds)) · \(Self.plural(total.days, "den", "dny", "dní")) \(L10n.t("se schůzkou"))"
                              : names[day].capitalized(with: Self.locale))
                    }
                }
            }
        }
    }

    /// Hours on a weekday bar with one decimal: "8,5 h", "0,2 h"; English "8.5 h". Under 6 minutes, which would read
    /// "0,0 h" or "0,1 h" beside a meeting, the minutes: "2 min".
    static func barHours(_ seconds: TimeInterval) -> String {
        if seconds < 360 { return "\(max(1, Int((seconds / 60).rounded()))) min" }
        return (seconds / 3600).formatted(.number.precision(.fractionLength(1)).locale(locale)) + " h"
    }

    private func longestCard(_ stats: MeetingStats) -> some View {
        OverviewKit.card {
            OverviewKit.caption(L10n.t("Nejdelší schůzka"))
            if let longest = stats.longest {
                meetingTitle(longest.title)
                Text(Self.dateText(longest.start))
                    .font(.fig(12))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                footer(value: Self.duration(longest.duration), button: L10n.t("Otevřít"), url: longest.url)
            }
        }
    }

    private func seriesCard(_ stats: MeetingStats) -> some View {
        OverviewKit.card {
            OverviewKit.caption(L10n.t("Nejčastější schůzka"))
            if let series = stats.series {
                meetingTitle(series.title)
                Text(L10n.f("průměrně %@", Self.duration(series.averageSeconds)))
                    .font(.fig(12))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                footer(value: "\(series.count)×", button: L10n.t("Otevřít poslední"), url: series.latest)
            } else {
                Text(L10n.t("Žádný název schůzky se zatím neopakuje."))
                    .font(.fig(13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
        }
    }

    private func meetingTitle(_ title: String?) -> some View {
        Text(title ?? L10n.t("Schůzka bez názvu"))
            .font(.fig(18, .semibold))
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Big value on the left, a button that opens the meeting on the right; in a narrow card the button goes
    /// under the value, so the value is never cut short.
    private func footer(value: String, button: String, url: URL) -> some View {
        let number = Text(value)
            .font(.fig(30, .semibold))
            .lineLimit(1)
            .fixedSize()
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .lastTextBaseline) {
                number
                Spacer(minLength: 8)
                openButton(button, url: url)
            }
            VStack(alignment: .leading, spacing: 8) {
                number
                openButton(button, url: url)
            }
        }
    }

    @ViewBuilder
    private func openButton(_ title: String, url: URL) -> some View {
        if let open {
            Button {
                open(url)
            } label: {
                Text(title).lineLimit(1).fixedSize()
            }
            .controlSize(.regular)
        }
    }

    /// One line high whatever the width: a wrapped label would squeeze the big number above it. At the
    /// narrowest window (860 pt with the sidebar) "Nejdelší schůzka" needs about 0.7 to fit whole.
    private func valueRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.fig(14))
                .lineLimit(1)
                .minimumScaleFactor(0.65)
            Spacer(minLength: 8)
            Text(value)
                .font(.fig(14, .semibold))
                .lineLimit(1)
                .fixedSize()
        }
    }

    // MARK: - Empty state

    private var emptyState: some View {
        OverviewKit.card {
            Image(systemName: "record.circle")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(Theme.accentDeep)
            Text(L10n.t("Zatím žádné schůzky"))
                .font(.fig(24, .semibold))
            Text(L10n.t("Nahraj první schůzku přes Notetaker. Tady pak uvidíš, kolik času na schůzkách trávíš, kolik z toho mluvíš ty a s kým se potkáváš nejčastěji."))
                .font(.fig(13))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 460, alignment: .leading)
        }
        .padding(.vertical, 8)
    }

    /// Text on the two darkest bars: white on deep Emerald, deep Emerald on the bright green of dark mode
    /// (white on that green could not be read).
    static let onDarkBar = Theme.dynamic(light: (1, 1, 1), dark: (0.055, 0.227, 0.184))

    // MARK: - Formatting

    private static var locale: Locale { Locale(identifier: L10n.language == "en" ? "en_US" : "cs_CZ") }

    /// "1 schůzka", "3 schůzky", "5 schůzek"; English "1 meeting", "5 meetings".
    static func plural(_ count: Int, _ one: String, _ few: String, _ many: String) -> String {
        "\(count) \(pluralWord(count, one, few, many))"
    }

    /// The word alone, for a caption under a big number: "schůzka", "schůzky", "schůzek"; "meeting", "meetings".
    static func pluralWord(_ count: Int, _ one: String, _ few: String, _ many: String) -> String {
        if L10n.language == "en" { return L10n.t(count == 1 ? one : many) }
        return count == 1 ? one : (2...4).contains(count) ? few : many
    }

    static func meetingCount(_ count: Int) -> String { plural(count, "schůzka", "schůzky", "schůzek") }

    /// "1 h 25 min", "40 min", "0 min".
    static func duration(_ seconds: TimeInterval) -> String {
        let minutes = Int((seconds / 60).rounded())
        let hours = minutes / 60
        if hours == 0 { return "\(minutes) min" }
        return minutes % 60 == 0 ? "\(hours) h" : "\(hours) h \(minutes % 60) min"
    }

    /// Big-number form: whole hours from ten hours up ("38 h"), "6 h 40 min" below.
    static func compactDuration(_ seconds: TimeInterval) -> String {
        seconds >= 10 * 3600 ? "\(Int((seconds / 3600).rounded())) h" : duration(seconds)
    }

    private static func dateText(_ date: Date) -> String {
        date.formatted(.dateTime.day().month(.wide).year().hour().minute().locale(locale))
    }
}
