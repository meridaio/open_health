import SwiftUI

/// The Today tab: Readiness first, then the stats behind it, last night, vitals and the day.
struct HomeView: View {
    let s: Summary
    @ObservedObject var ring: RingSync
    let workouts: [PersonalWorkout]
    let open: (AppRoute) -> Void
    let onProfile: () -> Void
    let onRing: () -> Void
    let onWorkouts: () -> Void
    @AppStorage(UnitSystem.storageKey) private var units: UnitSystem = .deviceDefault

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let error = s.error {
                    Text(error).font(Obs.prose(15)).foregroundStyle(Obs.ink2).padding(.horizontal, 8)
                } else {
                    if let restMode = s.restMode, restMode.active {
                        RestModeBanner(restMode: restMode, onManage: { open(.restMode) })
                    }
                    readiness
                    if let radar = s.symptoms, radar.available, radar.trafficLight != "NO_SIGNS" {
                        IllnessCard(illness: radar).obsCard()
                        if let restMode = s.restMode, restMode.suggest_rest_mode, !restMode.active {
                            RestModePromptCard(reason: restMode.suggestion_reason, radarDate: radar.date)
                        }
                    }
                    if let day = s.days.first {
                        if let night = s.night(forDay: day) { nightCard(night, day) }
                        vitals
                        activityCard(day)
                        if s.stress != nil {
                            DaytimeStressHomeCard(summary: s, day: day, open: open)
                        }
                    }
                    if let circadian = s.circadian {
                        CircadianHomeCard(circadian: circadian, open: open)
                    }
                    if let resilience = s.resilience, resilience.available {
                        ResilienceHomeCard(resilience: resilience, open: open)
                    }
                }
                if !workouts.isEmpty {
                    WorkoutsHomeSection(workouts: workouts,
                                        onOpenAll: onWorkouts,
                                        onSelect: { open(.workoutDetail($0)) })
                }
                if s.error == nil, !s.days.isEmpty { allDays }
                clockWarnings
            }
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 32)
        }
        .navigationTitle("Tracen")
        .toolbarTitleDisplayMode(.inlineLarge)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: onProfile) { Image(systemName: "person").foregroundStyle(Obs.ink) }
                    .accessibilityLabel("Profile")
            }
            ToolbarItem(placement: .topBarTrailing) {
                SyncIndicatorButton(ring: ring, batteryPct: s.device?.battery_pct, action: onRing)
            }
        }
    }

    @ViewBuilder private var readiness: some View {
        let latest = s.readiness.last
        Button { open(.readiness) } label: {
            GradeHero(grade: latest?.grade, score: latest?.score, title: "Readiness",
                      detail: latest.map { DayText.long($0.date) } ?? "Sleep with the ring on, then sync")
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Shows how it is scored")
        .padding(.horizontal, 8)
        if let digest = s.digest {
            Text(digest).font(Obs.prose(17)).foregroundStyle(Obs.ink)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8)
        }
        if let latest {
            Button { open(.readiness) } label: { StatStrip(stats: latest.stats).contentShape(Rectangle()) }
                .buttonStyle(.plain)
        }
    }

    private func nightCard(_ night: NightRow, _ day: String) -> some View {
        Button { open(.dayReport(ReportSel(day: day, sleep: true))) } label: {
            VStack(alignment: .leading, spacing: 12) {
                cardHeader(day == DayText.today ? "Last night" : "Night to \(DayText.short(day))",
                           night.in_bed_h.map { String(format: "%.1f h in bed", $0) })
                if night.hasHypnogram {
                    HypnoCanvas(stages: night.chartStages, span: [0, 1]).frame(height: 76)
                }
                HStack {
                    Text(night.start ?? "–")
                    Spacer()
                    Text(night.end ?? "–")
                }
                .font(Obs.mono(13)).foregroundStyle(Obs.muted)
            }
            .obsCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var vitals: some View {
        let temperatures = s.nightlySeries(\.skin_temp).suffix(14).map { units.temperature($0.value) }
        let oxygen = s.nightlySeries(\.spo2_mean).suffix(14).map(\.value)
        return HStack(alignment: .top, spacing: 12) {
            VitalCell(kind: .hrv, label: "HRV", value: s.vitals.hrv.latest, series: s.vitals.hrv.series,
                      accent: Obs.hrv, open: open)
            VitalCell(kind: .heartRate, label: "Resting HR", value: s.vitals.rhr.latest, series: s.vitals.rhr.series,
                      accent: Obs.heart, open: open)
            VitalCell(kind: .temp, label: "Skin", value: temperatures.last, series: Array(temperatures),
                      accent: Obs.temperature, open: open)
            VitalCell(kind: .oxygen, label: "Blood O₂", value: oxygen.last, series: Array(oxygen),
                      accent: Obs.oxygen, open: open)
        }
        .obsCard()
    }

    private func activityCard(_ day: String) -> some View {
        let stat = s.activity_daily[day]
        return Button { open(.dayReport(ReportSel(day: day, sleep: false))) } label: {
            VStack(alignment: .leading, spacing: 12) {
                cardHeader("Activity", stat.map {
                    "\(Int($0.steps ?? 0).formatted()) steps · \(Int($0.active_kcal ?? 0).formatted()) kcal"
                })
                LiveClock { now in
                    MovementRidge(profile: s.activity_profile[day] ?? [],
                                  nowFraction: Summary.dayNowFraction(for: day, now: now))
                }
            }
            .obsCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func cardHeader(_ title: String, _ detail: String?) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(Obs.prose(17, .semibold)).foregroundStyle(Obs.ink)
            Spacer()
            if let detail { Text(detail).font(Obs.mono(14)).foregroundStyle(Obs.muted) }
        }
    }

    private var allDays: some View {
        Button { open(.allDays) } label: {
            HStack {
                Text("All days").font(Obs.prose(17, .semibold)).foregroundStyle(Obs.ink)
                Spacer()
                Text("\(s.days.count)").font(Obs.mono(14)).foregroundStyle(Obs.muted)
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(Obs.trace)
            }
            .obsCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Nights the shared core withheld because the ring clock could not be resolved
    /// unambiguously (missing anchor, accelerated counter, or multi-reboot stall).
    @ViewBuilder private var clockWarnings: some View {
        if let warnings = s.clock?.warnings, !warnings.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ObsTag("ring clock", icon: "clock.badge.exclamationmark")
                ForEach(warnings, id: \.self) { warning in
                    Text(warning).font(Obs.prose(14)).foregroundStyle(Obs.bad)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .obsCard()
        }
    }
}

/// One vital on the home: label, latest night and its trend. Opens the full trend.
private struct VitalCell: View {
    let kind: VitalKind
    let label: String
    let value: Double?
    let series: [Double]
    let accent: Color
    let open: (AppRoute) -> Void
    @AppStorage(UnitSystem.storageKey) private var units: UnitSystem = .deviceDefault

    private var reading: String {
        guard let value else { return "–" }
        return kind.decimals > 0 ? String(format: "%.\(kind.decimals)f", value) : "\(Int(value.rounded()))"
    }

    var body: some View {
        Button { open(.vital(kind)) } label: {
            VStack(alignment: .leading, spacing: 6) {
                Text(label).font(Obs.prose(13)).foregroundStyle(Obs.muted)
                (Text(reading).font(Obs.mono(22, .semibold)).foregroundStyle(Obs.ink)
                 + Text(" " + kind.unit(units)).font(Obs.prose(12)).foregroundStyle(Obs.muted))
                if series.count > 1 { Sparkline(series: series, accent: accent) }
            }
            .lineLimit(1).minimumScaleFactor(0.7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(kind.title)
        .accessibilityValue("\(reading) \(kind.unit(units))")
        .accessibilityHint("Shows the trend over time")
        .accessibilityAddTraits(.isButton)
    }
}
