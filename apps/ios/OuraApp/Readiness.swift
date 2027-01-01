import SwiftUI

// Letter grades: Readiness as the average of five stats, all scored in the shared core
// (crates/oura-summary/src/readiness.rs). The web dashboard shows the same letters.

/// "2026-12-30" as people read dates.
enum DayText {
    private static let ymd: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"; return f
    }()
    private static func formatter(_ template: String) -> DateFormatter {
        let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate(template); return f
    }
    private static let longFormat = formatter("EEEEMMMMd")
    private static let shortFormat = formatter("EEEMMMd")
    private static let weekdayFormat = formatter("EEE")
    private static func text(_ day: String, _ f: DateFormatter) -> String {
        ymd.date(from: day).map(f.string) ?? day
    }
    static func long(_ day: String) -> String { text(day, longFormat) }
    static func short(_ day: String) -> String { text(day, shortFormat) }
    static func weekday(_ day: String) -> String { text(day, weekdayFormat) }
    static var today: String { ymd.string(from: Date()) }
    static func adding(_ days: Int, to day: String) -> String? {
        ymd.date(from: day)
            .flatMap { Calendar.current.date(byAdding: .day, value: days, to: $0) }
            .map(ymd.string)
    }
}

/// The large letter with its number beside it, at the top of a graded screen.
struct GradeHero: View {
    let grade: String?
    let score: Double?
    let title: String
    let detail: String
    var body: some View {
        HStack(spacing: 20) {
            Text(grade ?? "–")
                .font(.system(size: 104, weight: .bold))
                .foregroundStyle(Obs.grade(grade))
                .frame(height: 84)
            VStack(alignment: .leading, spacing: 1) {
                if let score {
                    Text("\(Int(score))").font(Obs.mono(42, .semibold)).foregroundStyle(Obs.ink)
                }
                Text(title).font(Obs.prose(18, .semibold)).foregroundStyle(Obs.ink)
                Text(detail).font(Obs.prose(15)).foregroundStyle(Obs.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue([grade.map { "Grade \($0)" }, score.map { "\(Int($0))" }, detail]
            .compactMap { $0 }.joined(separator: ", "))
    }
}

/// The five stats side by side, for the home.
struct StatStrip: View {
    let stats: [GradedStat]
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            ForEach(stats) { stat in
                VStack(spacing: 5) {
                    Text(stat.name).font(Obs.prose(13)).foregroundStyle(Obs.muted)
                        .lineLimit(1).minimumScaleFactor(0.75)
                    Text(stat.isPaused ? "–" : (stat.grade ?? "–")).font(Obs.prose(30, .semibold))
                        .foregroundStyle(stat.isPaused ? Obs.muted : Obs.grade(stat.grade))
                    Text(stat.isPaused ? "Paused" : (stat.score.map { "\(Int($0))" } ?? " "))
                        .font(Obs.mono(stat.isPaused ? 11 : 15, .medium))
                        .foregroundStyle(stat.isPaused ? Obs.bad : Obs.ink)
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Obs.rule)
                            if !stat.isPaused {
                                Capsule().fill(Obs.grade(stat.grade))
                                    .frame(width: geo.size.width * (stat.score ?? 0) / 100)
                            }
                        }
                    }
                    .frame(height: 3)
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(stat.name)
                .accessibilityValue(stat.spoken)
            }
        }
        .obsCard()
    }
}

struct ReadinessView: View {
    let s: Summary
    @State private var selected: String?

    private var week: [ReadinessDay] { Array(s.readiness.suffix(7)) }
    private var day: ReadinessDay? { s.readiness.first { $0.date == selected } ?? s.readiness.last }

    var body: some View {
        ZStack {
            Obs.canvas
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let restMode = s.restMode, restMode.active {
                        NavigationLink(value: AppRoute.restMode) {
                            HStack(spacing: 10) {
                                Image(systemName: "bed.double")
                                    .foregroundStyle(Obs.bad)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Rest Mode active (\(restMode.current?.reasonLabel ?? "Rest"))")
                                        .font(Obs.prose(14, .semibold))
                                        .foregroundStyle(Obs.ink)
                                    Text("Activity & Fitness paused · baselines protected")
                                        .font(Obs.prose(12))
                                        .foregroundStyle(Obs.muted)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(Obs.trace)
                            }
                            .obsCard()
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    if let day {
                        GradeHero(grade: day.grade, score: day.score, title: "Readiness",
                                  detail: day.date == s.readiness.last?.date
                                      ? day.explanation : DayText.long(day.date))
                            .padding(.horizontal, 8)
                        weekStrip(current: day.date)
                        statRows(day)
                        Text("S 95 and up  ·  A 85 to 94  ·  B 75 to 84  ·  C below 75")
                            .font(Obs.prose(13)).foregroundStyle(Obs.muted)
                            .frame(maxWidth: .infinity)
                    } else {
                        Text("Sleep with the ring on, then sync, to get your first grades.")
                            .font(Obs.prose(16)).foregroundStyle(Obs.ink2)
                            .padding(.horizontal, 8)
                    }
                    if s.restMode?.active != true {
                        NavigationLink(value: AppRoute.restMode) {
                            HStack {
                                ObsTag("rest mode", icon: "bed.double")
                                Spacer()
                                Text("Manage").font(Obs.prose(14)).foregroundStyle(Obs.muted)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(Obs.trace)
                            }
                            .obsCard()
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    if let resilience = s.resilience {
                        if resilience.available {
                            NavigationLink(value: AppRoute.resilience) {
                                ResilienceCard(resilience: resilience)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        } else {
                            ResilienceCard(resilience: resilience)
                        }
                    }
                    if let radar = s.symptoms, radar.available {
                        IllnessCard(illness: radar).obsCard()
                        if let restMode = s.restMode, restMode.suggest_rest_mode, !restMode.active {
                            RestModePromptCard(reason: restMode.suggestion_reason, radarDate: radar.date)
                        }
                    }
                    if let vo = s.fitness?.vo2max {
                        ObsStat(label: "VO₂max estimate", value: String(format: "%.1f ml/kg/min", vo)).obsCard()
                    }
                }
                .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 32)
            }
        }
        .navigationTitle("Readiness")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
    }

    private func weekStrip(current: String) -> some View {
        HStack(spacing: 2) {
            ForEach(week) { day in
                Button { selected = day.date } label: {
                    VStack(spacing: 5) {
                        Text(DayText.weekday(day.date)).font(Obs.prose(13)).foregroundStyle(Obs.muted)
                            .lineLimit(1).minimumScaleFactor(0.75)
                        Text(day.grade ?? "–").font(Obs.prose(24, .semibold)).foregroundStyle(Obs.grade(day.grade))
                        Text(day.score.map { "\(Int($0))" } ?? " ").font(Obs.mono(14)).foregroundStyle(Obs.ink)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                    .background(day.date == current ? Obs.rule : .clear,
                                in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(DayText.long(day.date))
                .accessibilityValue(day.score.map { "Grade \(day.grade ?? ""), \(Int($0))" } ?? "No grade")
                .accessibilityAddTraits(day.date == current ? .isSelected : [])
            }
        }
        .obsCard(padding: 8)
    }

    private func statRows(_ day: ReadinessDay) -> some View {
        VStack(spacing: 0) {
            ForEach(day.stats) { stat in
                NavigationLink(value: route(stat, day)) { row(stat, until: day.date) }
                    .buttonStyle(.plain)
                if stat.id != day.stats.last?.id { Rectangle().fill(Obs.rule).frame(height: 1) }
            }
        }
        .obsCard()
    }

    private func row(_ stat: GradedStat, until date: String) -> some View {
        let history = s.readiness.filter { $0.date <= date }.suffix(7)
            .compactMap { $0.stat(stat.key)?.score }
        return HStack(spacing: 14) {
            Text(stat.isPaused ? "–" : (stat.grade ?? "–"))
                .font(Obs.prose(32, .semibold))
                .foregroundStyle(stat.isPaused ? Obs.muted : Obs.grade(stat.grade))
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(stat.name).font(Obs.prose(17, .semibold)).foregroundStyle(Obs.ink)
                    if stat.isPaused {
                        Text("Paused")
                            .font(Obs.mono(11, .semibold))
                            .foregroundStyle(Obs.bad)
                    }
                }
                Text(stat.note ?? stat.missing).font(Obs.prose(14)).foregroundStyle(Obs.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !stat.isPaused && history.count > 1 {
                Sparkline(series: history, accent: Obs.grade(stat.grade)).frame(width: 52)
            }
            Text(stat.isPaused ? "" : (stat.score.map { "\(Int($0))" } ?? ""))
                .font(Obs.mono(18, .semibold)).foregroundStyle(Obs.ink)
                .frame(minWidth: 26, alignment: .trailing)
            Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(Obs.trace)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 13)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(stat.name)
        .accessibilityValue("\(stat.spoken). \(stat.note ?? stat.missing)")
    }

    /// Where the numbers behind a stat already live.
    private func route(_ stat: GradedStat, _ day: ReadinessDay) -> AppRoute {
        switch stat.key {
        case "rest" where s.sleepDebt != nil: return .sleepDebt
        case "recovery": return .vital(.hrv)
        case "activity":
            return .dayReport(ReportSel(day: DayText.adding(-1, to: day.date) ?? day.date, sleep: false))
        case "fitness": return .vital(.heartRate)
        default: return .dayReport(ReportSel(day: day.date, sleep: true))
        }
    }
}
