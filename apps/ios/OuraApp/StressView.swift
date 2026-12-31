import SwiftUI

// Daytime Stress & 14-day Resilience — native Tracen views over the shared Rust summary
// (`crates/oura-summary/src/stress.rs`). The web dashboard renders the exact same JSON.

enum StressZone: Int, CaseIterable, Identifiable {
    case restored = 0
    case relaxed = 1
    case engaged = 2
    case stressed = 3

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .restored: return "Restored"
        case .relaxed: return "Relaxed"
        case .engaged: return "Engaged"
        case .stressed: return "Stressed"
        }
    }

    var color: Color { Obs.stressZone(rawValue) }

    static func from(code: Double) -> StressZone {
        StressZone(rawValue: Int(code.rounded())) ?? .relaxed
    }
}

enum StressDuration {
    static func format(_ minutes: Int) -> String {
        let clamped = max(0, minutes)
        let h = clamped / 60
        let m = clamped % 60
        if h == 0 { return "\(m) min" }
        if m == 0 { return "\(h) h" }
        return "\(h) h \(m) min"
    }

    static func compact(_ minutes: Int) -> String {
        let clamped = max(0, minutes)
        let h = clamped / 60
        let m = clamped % 60
        if h == 0 { return "\(m)m" }
        if m == 0 { return "\(h)h" }
        return "\(h)h \(m)m"
    }
}

/// Time-aligned daytime stress samples on the local clock for interactive scrubbing.
struct StressTimeline {
    struct Point: Equatable {
        let unix: Double
        let hour: Double       // hours since local midnight (0...24)
        let intensity: Double  // 0...100 (0 = restored, 100 = peak stress)
        let zone: StressZone
    }

    struct ScrubReading: Equatable {
        let hour: Double
        let clock: String
        let intensity: Double?
        let zone: StressZone?
    }

    let startHour: Double
    let endHour: Double
    let points: [Point]

    /// Maximum gap bridged by a continuous line (30 min); active movement or missing
    /// readings stay visible as gaps.
    static let maxGapSeconds: Double = 30 * 60

    init(day: StressDay, tzHours: Double) {
        let offsetSeconds = (tzHours * 3600).rounded()
        let parsed: [Point] = day.samples.compactMap { row in
            guard row.count >= 3 else { return nil }
            let unix = row[0], intensity = row[1], code = row[2]
            guard unix.isFinite, intensity.isFinite, code.isFinite else { return nil }
            let localSeconds = unix + offsetSeconds
            let secOfDay = ((localSeconds.truncatingRemainder(dividingBy: 86_400)) + 86_400)
                .truncatingRemainder(dividingBy: 86_400)
            return Point(
                unix: unix,
                hour: secOfDay / 3600.0,
                intensity: min(100, max(0, intensity)),
                zone: StressZone.from(code: code)
            )
        }
        .sorted { $0.unix < $1.unix }

        self.points = parsed
        if let first = parsed.first, let last = parsed.last {
            let lo = max(0, floor(first.hour) - 1)
            let hi = min(24, ceil(last.hour) + 1)
            self.startHour = lo
            self.endHour = max(lo + 4, hi)
        } else {
            self.startHour = 7
            self.endHour = 23
        }
    }

    func segments(maxGapSeconds: Double = StressTimeline.maxGapSeconds) -> [[Point]] {
        guard !points.isEmpty else { return [] }
        var out: [[Point]] = [[points[0]]]
        for pt in points.dropFirst() {
            if let prev = out[out.count - 1].last, pt.unix - prev.unix > maxGapSeconds {
                out.append([pt])
            } else {
                out[out.count - 1].append(pt)
            }
        }
        return out
    }

    func reading(atFraction fraction: Double) -> ScrubReading {
        let f = min(1, max(0, fraction.isFinite ? fraction : 0))
        let span = max(1, endHour - startHour)
        let hour = startHour + f * span
        let clock = Self.clockLabel(hour)
        guard !points.isEmpty else {
            return ScrubReading(hour: hour, clock: clock, intensity: nil, zone: nil)
        }
        let nearest = points.min { abs($0.hour - hour) < abs($1.hour - hour) }
        guard let nearest, abs(nearest.hour - hour) <= 0.35 else {
            return ScrubReading(hour: hour, clock: clock, intensity: nil, zone: nil)
        }
        return ScrubReading(hour: hour, clock: clock, intensity: nearest.intensity, zone: nearest.zone)
    }

    static func clockLabel(_ hour: Double) -> String {
        let totalMinutes = ((Int((hour * 60).rounded()) % 1440) + 1440) % 1440
        return String(format: "%02d:%02d", totalMinutes / 60, totalMinutes % 60)
    }
}

// MARK: - Daytime Stress views

/// Proportional horizontal bar across the four physiological stress zones.
struct StressZoneBar: View {
    let day: StressDay
    var height: CGFloat = 8

    var body: some View {
        let total = max(1, day.totalMinutes)
        let parts: [(StressZone, Int)] = [
            (.restored, day.restored_min),
            (.relaxed, day.relaxed_min),
            (.engaged, day.engaged_min),
            (.stressed, day.stressed_min),
        ]
        GeometryReader { geo in
            HStack(spacing: 1.5) {
                ForEach(parts, id: \.0.id) { zone, mins in
                    if mins > 0 {
                        Capsule()
                            .fill(zone.color)
                            .frame(width: max(4, geo.size.width * CGFloat(mins) / CGFloat(total)))
                    }
                }
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

/// Interactive, touch-scrubbable Daytime Stress chart with four physiological zone bands.
struct DaytimeStressChart: View {
    let timeline: StressTimeline
    var interactive: Bool = true
    var height: CGFloat = 152
    @State private var cursorF: Double? = nil

    private var ticks: [Double] {
        let span = timeline.endHour - timeline.startHour
        let step: Double = span <= 10 ? 2 : (span <= 16 ? 3 : 6)
        var out: [Double] = [timeline.startHour]
        var h = ceil(timeline.startHour / step) * step
        while h < timeline.endHour {
            if h - timeline.startHour >= 1 { out.append(h) }
            h += step
        }
        if timeline.endHour - (out.last ?? timeline.startHour) >= 1 {
            out.append(timeline.endHour)
        }
        return out
    }

    private func badgeText(for reading: StressTimeline.ScrubReading) -> String {
        if let zone = reading.zone, let intensity = reading.intensity {
            return "\(reading.clock) · \(zone.label) · \(Int(intensity.rounded()))"
        }
        return reading.clock
    }

    var body: some View {
        VStack(spacing: 7) {
            GeometryReader { geo in
                let plotW = geo.size.width
                ZStack(alignment: .topLeading) {
                    Canvas { ctx, size in
                        let span = max(1, timeline.endHour - timeline.startHour)
                        let xOf: (Double) -> CGFloat = { hour in
                            size.width * CGFloat((hour - timeline.startHour) / span)
                        }
                        let yOf: (Double) -> CGFloat = { intensity in
                            6 + (1 - CGFloat(min(100, max(0, intensity)) / 100.0)) * (size.height - 12)
                        }

                        // Subtle horizontal zone bands (Stressed top → Restored bottom)
                        let bands: [(Double, Double, Color)] = [
                            (75, 100, Obs.stressStressed.opacity(0.08)),
                            (50, 75, Obs.stressEngaged.opacity(0.06)),
                            (25, 50, Obs.stressRelaxed.opacity(0.05)),
                            (0, 25, Obs.stressRestored.opacity(0.07)),
                        ]
                        for (lo, hi, color) in bands {
                            let top = yOf(hi), bot = yOf(lo)
                            ctx.fill(Path(CGRect(x: 0, y: top, width: size.width, height: max(0, bot - top))),
                                     with: .color(color))
                        }

                        // Zone threshold hairlines at 25 / 50 / 75
                        for level in [25.0, 50.0, 75.0] {
                            let y = yOf(level)
                            var line = Path()
                            line.move(to: CGPoint(x: 0, y: y))
                            line.addLine(to: CGPoint(x: size.width, y: y))
                            ctx.stroke(
                                line,
                                with: .color(level == 50.0 ? Obs.trace.opacity(0.55) : Obs.rule),
                                style: StrokeStyle(lineWidth: level == 50.0 ? 0.75 : 0.5, dash: level == 50.0 ? [3, 3] : [])
                            )
                        }

                        // Vertical hour hairlines
                        for hour in ticks {
                            let x = xOf(hour)
                            var line = Path()
                            line.move(to: CGPoint(x: x, y: 0))
                            line.addLine(to: CGPoint(x: x, y: size.height))
                            ctx.stroke(line, with: .color(Obs.rule), lineWidth: 0.5)
                        }

                        // Contiguous curve segments & zone-colored sample dots
                        for segment in timeline.segments() {
                            if segment.count > 1 {
                                var path = Path()
                                path.move(to: CGPoint(x: xOf(segment[0].hour), y: yOf(segment[0].intensity)))
                                for pt in segment.dropFirst() {
                                    path.addLine(to: CGPoint(x: xOf(pt.hour), y: yOf(pt.intensity)))
                                }
                                ctx.stroke(
                                    path,
                                    with: .color(Obs.ink.opacity(0.45)),
                                    style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
                                )
                            }
                            for pt in segment {
                                let center = CGPoint(x: xOf(pt.hour), y: yOf(pt.intensity))
                                let r: CGFloat = interactive ? 2.6 : 2.0
                                let dot = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
                                ctx.fill(Path(ellipseIn: dot), with: .color(pt.zone.color))
                            }
                        }
                    }

                    if interactive, let f = cursorF, plotW > 0 {
                        let reading = timeline.reading(atFraction: f)
                        let cursorX = CGFloat(f) * plotW
                        Rectangle()
                            .fill(Obs.ink.opacity(0.85))
                            .frame(width: 1, height: height)
                            .offset(x: min(max(0, cursorX), max(0, plotW - 1)))
                            .allowsHitTesting(false)
                        ClampedXLayout(x: cursorX) {
                            Text(badgeText(for: reading))
                                .font(Obs.mono(12, .medium))
                                .foregroundStyle(Obs.paper)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(reading.zone?.color ?? Obs.ink, in: RoundedRectangle(cornerRadius: 4))
                        }
                        .frame(width: plotW)
                        .offset(y: -2)
                        .allowsHitTesting(false)
                    }
                }
                .overlay {
                    if interactive {
                        ChartScrub(onMove: { x in
                            guard plotW > 0 else { return }
                            cursorF = Double(max(0, min(1, x / plotW)))
                        }, onEnd: { cursorF = nil })
                    }
                }
            }
            .frame(height: height)

            GeometryReader { g in
                let span = max(1, timeline.endHour - timeline.startHour)
                ForEach(ticks, id: \.self) { hour in
                    let rawX = g.size.width * CGFloat((hour - timeline.startHour) / span)
                    Text(String(format: "%02d", Int(hour.rounded()) % 24))
                        .font(Obs.mono(11)).foregroundStyle(Obs.ink2)
                        .frame(width: 24)
                        .position(x: min(max(12, rawX), g.size.width - 12), y: 6)
                }
            }
            .frame(height: 12)
        }
    }
}

/// Compact Daytime Stress card for the Home screen.
struct DaytimeStressHomeCard: View {
    let summary: Summary
    let day: String
    let open: (AppRoute) -> Void

    private var stressDay: StressDay? { summary.stress?.daily[day] }
    private var tzHours: Double { summary.tz ?? Double(TimeZone.current.secondsFromGMT()) / 3600.0 }

    var body: some View {
        Button { open(.stress(day)) } label: {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Daytime stress").font(Obs.prose(17, .semibold)).foregroundStyle(Obs.ink)
                    Spacer()
                    if let d = stressDay, d.valid_samples > 0 {
                        Text("\(StressDuration.compact(d.stressed_min)) stressed · \(StressDuration.compact(d.restored_min)) restored")
                            .font(Obs.mono(13)).foregroundStyle(Obs.muted)
                            .lineLimit(1).minimumScaleFactor(0.8)
                    } else {
                        Text("Waiting for awake HRV").font(Obs.mono(13)).foregroundStyle(Obs.muted)
                    }
                }
                if let d = stressDay, d.valid_samples > 0 {
                    DaytimeStressChart(timeline: StressTimeline(day: d, tzHours: tzHours), interactive: false, height: 74)
                    StressZoneBar(day: d, height: 6)
                } else {
                    Text("Sync after wearing the ring while awake and seated with Daytime HR active to map your daytime stress zones.")
                        .font(Obs.prose(14)).foregroundStyle(Obs.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .obsCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Daytime Stress section embedded in `ActivityReport` on the Day Report screen.
struct DaytimeStressSection: View {
    let s: Summary
    let day: String

    private var stressDay: StressDay? { s.stress?.daily[day] }
    private var tzHours: Double { s.tz ?? Double(TimeZone.current.secondsFromGMT()) / 3600.0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Rule("Daytime stress")
                Spacer()
                if let d = stressDay, d.valid_samples > 0 {
                    Text(Obs.sentence(d.status.replacingOccurrences(of: "_", with: " ")))
                        .font(Obs.mono(13, .medium))
                        .foregroundStyle(statusColor(d.status))
                }
            }
            if let d = stressDay, d.valid_samples > 0 {
                DaytimeStressChart(timeline: StressTimeline(day: d, tzHours: tzHours), interactive: true, height: 144)
                StressZoneBar(day: d, height: 8)
                stressZoneReadouts(d)
                if let base = d.baseline_hrv_ms {
                    let src = d.baseline_source == "nocturnal_fallback" ? "nocturnal baseline" : "daytime baseline"
                    Text("Sedentary awake HRV vs \(Int(base.rounded())) ms \(src) · \(d.valid_samples) windows (\(d.rejected_active_samples) active excluded)")
                        .font(Obs.mono(12)).foregroundStyle(Obs.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("No sedentary awake HRV readings for this day yet. Keep Daytime HR active and sync to build your daytime stress curve.")
                    .font(Obs.prose(14)).foregroundStyle(Obs.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .obsCard()
    }

    private func stressZoneReadouts(_ d: StressDay) -> some View {
        let cols = [GridItem(.flexible()), GridItem(.flexible())]
        return LazyVGrid(columns: cols, alignment: .leading, spacing: 14) {
            Readout(value: StressDuration.format(d.stressed_min), caption: "stressed", accent: Obs.stressStressed)
            Readout(value: StressDuration.format(d.engaged_min), caption: "engaged", accent: Obs.stressEngaged)
            Readout(value: StressDuration.format(d.relaxed_min), caption: "relaxed", accent: Obs.stressRelaxed)
            Readout(value: StressDuration.format(d.restored_min), caption: "restored", accent: Obs.stressRestored)
        }
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "restored": return Obs.stressRestored
        case "stressed": return Obs.stressStressed
        case "engaged": return Obs.stressEngaged
        default: return Obs.muted
        }
    }
}

/// Full-page Daytime Stress view reached from Home.
struct DaytimeStressDetailView: View {
    let s: Summary
    let day: String

    private var stressDay: StressDay? { s.stress?.daily[day] }
    private var tzHours: Double { s.tz ?? Double(TimeZone.current.secondsFromGMT()) / 3600.0 }

    var body: some View {
        ZStack {
            Obs.canvas
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let d = stressDay, d.valid_samples > 0 {
                        VStack(alignment: .leading, spacing: 14) {
                            HStack(alignment: .firstTextBaseline) {
                                Rule("Physiological arousal")
                                Spacer()
                                Text(DayText.short(day)).font(Obs.mono(13)).foregroundStyle(Obs.muted)
                            }
                            DaytimeStressChart(timeline: StressTimeline(day: d, tzHours: tzHours), interactive: true, height: 168)
                            zoneLegend
                            StressZoneBar(day: d, height: 8)
                        }
                        .obsCard()

                        let cols = [GridItem(.flexible()), GridItem(.flexible())]
                        LazyVGrid(columns: cols, alignment: .leading, spacing: 16) {
                            Readout(value: StressDuration.format(d.stressed_min), caption: "stressed", accent: Obs.stressStressed)
                            Readout(value: StressDuration.format(d.engaged_min), caption: "engaged", accent: Obs.stressEngaged)
                            Readout(value: StressDuration.format(d.relaxed_min), caption: "relaxed", accent: Obs.stressRelaxed)
                            Readout(value: StressDuration.format(d.restored_min), caption: "restored", accent: Obs.stressRestored)
                        }
                        .obsCard()

                        VStack(alignment: .leading, spacing: 10) {
                            Rule("Baseline and signal")
                            if let meanHrv = d.mean_hrv_ms {
                                ObsStat(label: "mean awake HRV", value: "\(Int(meanHrv.rounded())) ms", accent: Obs.hrv)
                            }
                            if let base = d.baseline_hrv_ms {
                                let label = d.baseline_source == "nocturnal_fallback" ? "baseline (nocturnal fallback)" : "daytime HRV baseline"
                                ObsStat(label: label, value: "\(Int(base.rounded())) ms")
                            }
                            ObsStat(label: "sedentary windows", value: "\(d.valid_samples) × 5 min")
                            if d.rejected_active_samples > 0 {
                                ObsStat(label: "active windows excluded", value: "\(d.rejected_active_samples)")
                            }
                        }
                        .obsCard()
                    } else {
                        VStack(alignment: .leading, spacing: 10) {
                            Rule("Building daytime stress")
                            Text("No sedentary awake HRV readings were captured for \(DayText.long(day)). Tracen enables Daytime HR automatically on sync; wear the ring during quiet awake periods and sync again to see your daytime stress timeline.")
                                .font(Obs.prose(15)).foregroundStyle(Obs.ink2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .obsCard()
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Rule("How it works")
                        Text("Daytime stress reads awake, sedentary 5-minute HRV (excluding sleep windows and movement above 1.8 MET) against your rolling personal HRV baseline. Lower HRV relative to your baseline signals higher physiological arousal (Engaged or Stressed); elevated HRV signals Relaxed or Restored recovery.")
                            .font(Obs.prose(14)).foregroundStyle(Obs.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .obsCard()
                }
                .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 32)
            }
        }
        .navigationTitle("Daytime stress")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
    }

    private var zoneLegend: some View {
        HStack(spacing: 8) {
            ForEach([StressZone.restored, .relaxed, .engaged, .stressed]) { zone in
                HStack(spacing: 4) {
                    Circle().fill(zone.color).frame(width: 7, height: 7)
                    Text(zone.label).font(Obs.mono(11)).foregroundStyle(Obs.ink2)
                }
                if zone != .stressed { Spacer(minLength: 0) }
            }
        }
        .lineLimit(1).minimumScaleFactor(0.8)
    }
}

// MARK: - Resilience views

/// Compact Resilience card surfaced on Home when available.
struct ResilienceHomeCard: View {
    let resilience: ResilienceSummary
    let open: (AppRoute) -> Void

    private var trendScores: [Double] {
        resilience.trend.compactMap(\.score)
    }

    var body: some View {
        Button { open(.resilience) } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 12) {
                    Text(resilience.grade ?? "–")
                        .font(Obs.prose(34, .bold))
                        .foregroundStyle(Obs.grade(resilience.grade))
                        .frame(width: 30)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("Resilience").font(Obs.prose(17, .semibold)).foregroundStyle(Obs.ink)
                            if let level = resilience.level {
                                Text("· \(level)").font(Obs.prose(15, .medium)).foregroundStyle(Obs.grade(resilience.grade))
                            }
                        }
                        Text(resilience.provisional ? "Provisional · overnight recovery" : "14-day strain vs. recovery")
                            .font(Obs.prose(13)).foregroundStyle(Obs.muted)
                    }
                    Spacer(minLength: 8)
                    if trendScores.count > 1 {
                        Sparkline(series: trendScores, accent: Obs.grade(resilience.grade))
                            .frame(width: 60)
                    }
                    if let score = resilience.score {
                        Text("\(Int(score.rounded()))")
                            .font(Obs.mono(18, .semibold)).foregroundStyle(Obs.ink)
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(Obs.trace)
                        .accessibilityHidden(true)
                }
                if let explanation = resilience.explanation {
                    Text(explanation)
                        .font(Obs.prose(14)).foregroundStyle(Obs.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .obsCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Resilience card embedded in `ReadinessView` (shows building-baseline state or full summary).
struct ResilienceCard: View {
    let resilience: ResilienceSummary

    private var trendScores: [Double] {
        resilience.trend.compactMap(\.score)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Rule("Resilience")
                Spacer()
                if resilience.available, let level = resilience.level {
                    Text(level).font(Obs.mono(14, .semibold)).foregroundStyle(Obs.grade(resilience.grade))
                } else {
                    Text("\(resilience.days_with_data)/\(resilience.min_days) nights")
                        .font(Obs.mono(13)).foregroundStyle(Obs.muted)
                }
            }

            if resilience.available {
                HStack(alignment: .center, spacing: 14) {
                    Text(resilience.grade ?? "–")
                        .font(Obs.prose(42, .bold))
                        .foregroundStyle(Obs.grade(resilience.grade))
                    VStack(alignment: .leading, spacing: 2) {
                        if let score = resilience.score {
                            Text("\(Int(score.rounded())) / 100")
                                .font(Obs.mono(20, .semibold)).foregroundStyle(Obs.ink)
                        }
                        Text(resilience.provisional
                             ? "Provisional · daytime HRV still building"
                             : "\(resilience.window_days)-day rolling capacity")
                            .font(Obs.prose(13)).foregroundStyle(Obs.muted)
                    }
                    Spacer()
                    if trendScores.count > 1 {
                        Sparkline(series: trendScores, accent: Obs.grade(resilience.grade))
                            .frame(width: 72)
                    }
                }

                ObsRule()
                axisRow(title: "Daytime stress balance", axis: resilience.daytime,
                        fallback: "Waiting for at least 3 days of awake sedentary HRV")
                axisRow(title: "Nighttime recovery", axis: resilience.nighttime,
                        fallback: "Needs 5 nights over the past 14 days")

                if let explanation = resilience.explanation {
                    Text(explanation)
                        .font(Obs.prose(14)).foregroundStyle(Obs.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text(resilience.explanation ?? "Wear the ring for at least \(resilience.min_days) nights over 14 days to build Resilience.")
                    .font(Obs.prose(14)).foregroundStyle(Obs.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .obsCard()
    }

    private func axisRow(title: String, axis: ResilienceAxis?, fallback: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(axis?.grade ?? "–")
                .font(Obs.prose(20, .semibold))
                .foregroundStyle(Obs.grade(axis?.grade))
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Obs.prose(14, .semibold)).foregroundStyle(Obs.ink)
                Text(axis?.note ?? fallback).font(Obs.prose(13)).foregroundStyle(Obs.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if let score = axis?.score {
                Text("\(Int(score.rounded()))").font(Obs.mono(15, .medium)).foregroundStyle(Obs.ink)
            }
        }
    }
}

/// Full-page Resilience view reached from Home or Readiness.
struct ResilienceDetailView: View {
    let resilience: ResilienceSummary

    private var trendPoints: [ResiliencePoint] {
        resilience.trend.filter { $0.score != nil }
    }

    var body: some View {
        ZStack {
            Obs.canvas
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if resilience.available {
                        GradeHero(
                            grade: resilience.grade,
                            score: resilience.score,
                            title: resilience.level ?? "Resilience",
                            detail: resilience.provisional
                                ? "Provisional · based on overnight recovery"
                                : "14-day balance of daytime stress and overnight recovery"
                        )
                        .padding(.horizontal, 8)

                        if trendPoints.count > 1 {
                            VStack(alignment: .leading, spacing: 12) {
                                Rule("14-day trend")
                                ResilienceTrendChart(points: trendPoints, accent: Obs.grade(resilience.grade))
                                HStack {
                                    Text(trendPoints.first.map { DayText.short($0.date) } ?? "")
                                    Spacer()
                                    Text(trendPoints.last.map { DayText.short($0.date) } ?? "")
                                }
                                .font(Obs.mono(12)).foregroundStyle(Obs.muted)
                            }
                            .obsCard()
                        }

                        VStack(alignment: .leading, spacing: 12) {
                            Rule("Contributing axes")
                            detailAxis("Daytime stress & restoration", axis: resilience.daytime,
                                       missing: "Needs at least 3 days of awake sedentary HRV in the past 14 days")
                            ObsRule()
                            detailAxis("Nighttime recovery", axis: resilience.nighttime,
                                       missing: "Needs at least 5 nights in the past 14 days")
                        }
                        .obsCard()

                        if let explanation = resilience.explanation {
                            VStack(alignment: .leading, spacing: 8) {
                                Rule("Summary")
                                Text(explanation)
                                    .font(Obs.prose(15)).foregroundStyle(Obs.ink2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .obsCard()
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 10) {
                            Rule("Building baseline")
                            Text(resilience.explanation ?? "Wear the ring for at least \(resilience.min_days) nights in the past 14 days to compute Resilience.")
                                .font(Obs.prose(15)).foregroundStyle(Obs.ink2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .obsCard()
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Rule("Tiers")
                        Text("Exceptional 90+  ·  Strong 80–89  ·  Solid 68–79  ·  Adequate 52–67  ·  Limited below 52")
                            .font(Obs.prose(13)).foregroundStyle(Obs.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .obsCard()
                }
                .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 32)
            }
        }
        .navigationTitle("Resilience")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
    }

    private func detailAxis(_ title: String, axis: ResilienceAxis?, missing: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(Obs.prose(16, .semibold)).foregroundStyle(Obs.ink)
                Spacer()
                if let score = axis?.score {
                    Text("\(axis?.grade ?? "") \(Int(score.rounded()))")
                        .font(Obs.mono(16, .semibold))
                        .foregroundStyle(Obs.grade(axis?.grade))
                } else {
                    Text("–").font(Obs.mono(16)).foregroundStyle(Obs.muted)
                }
            }
            Text(axis?.note ?? missing)
                .font(Obs.prose(14)).foregroundStyle(Obs.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct ResilienceTrendChart: View {
    let points: [ResiliencePoint]
    let accent: Color

    var body: some View {
        Canvas { ctx, size in
            let scores = points.compactMap(\.score)
            guard scores.count > 1 else { return }
            let lo = max(0, (scores.min() ?? 40) - 10)
            let hi = min(100, (scores.max() ?? 100) + 6)
            let span = max(10, hi - lo)
            let xOf: (Int) -> CGFloat = { i in
                CGFloat(i) / CGFloat(max(1, scores.count - 1)) * size.width
            }
            let yOf: (Double) -> CGFloat = { v in
                8 + (1 - CGFloat((v - lo) / span)) * (size.height - 16)
            }

            // Tier reference lines inside range (52 / 68 / 80 / 90)
            for ref in [52.0, 68.0, 80.0, 90.0] where ref > lo && ref < hi {
                let y = yOf(ref)
                var grid = Path()
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: size.width, y: y))
                ctx.stroke(grid, with: .color(Obs.rule), style: StrokeStyle(lineWidth: 0.6, dash: [3, 3]))
            }

            var line = Path()
            for (i, val) in scores.enumerated() {
                let pt = CGPoint(x: xOf(i), y: yOf(val))
                if i == 0 { line.move(to: pt) } else { line.addLine(to: pt) }
            }
            var area = line
            area.addLine(to: CGPoint(x: xOf(scores.count - 1), y: size.height))
            area.addLine(to: CGPoint(x: xOf(0), y: size.height))
            area.closeSubpath()
            ctx.fill(area, with: .color(accent.opacity(0.14)))
            ctx.stroke(line, with: .color(accent), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))

            for (i, val) in scores.enumerated() {
                let pt = CGPoint(x: xOf(i), y: yOf(val))
                let r: CGFloat = i == scores.count - 1 ? 3.2 : 2.2
                ctx.fill(Path(ellipseIn: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)),
                         with: .color(accent))
            }
        }
        .frame(height: 120)
        .accessibilityHidden(true)
    }
}
