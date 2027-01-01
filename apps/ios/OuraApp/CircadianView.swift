import SwiftUI

// Rest Mode + Circadian Rhythm & Sleep Regularity (SRI) — native Tracen views over the
// shared Rust summary (`crates/oura-summary/src/{rest_mode,circadian}.rs`).
// Persistence calls go straight through UniFFI (`oura-core`).

// MARK: - UniFFI bridge helpers

enum RestModeReason: String, CaseIterable, Identifiable {
    case sick, injured, travel, rest
    var id: String { rawValue }
    var label: String {
        switch self {
        case .sick: return "Sick"
        case .injured: return "Injured"
        case .travel: return "Travel"
        case .rest: return "Rest"
        }
    }
}

enum RestModeClient {
    private static let ymdFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func ymd(_ date: Date) -> String {
        ymdFormatter.string(from: date)
    }

    static var today: String { ymd(Date()) }

    static func start(
        startDay: String,
        endDay: String? = nil,
        reason: RestModeReason,
        note: String? = nil,
        dbPath: String = DB.readPath()
    ) throws -> RestPeriod {
        let cleanEnd = endDay.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        let cleanNote = note.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        let raw = try startRestMode(
            dbPath: dbPath,
            startDay: startDay,
            endDay: cleanEnd,
            reason: reason.rawValue,
            note: cleanNote
        )
        guard let data = raw.data(using: .utf8) else {
            throw NSError(domain: "io.merida.openoura.restmode", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid response from core."])
        }
        return try JSONDecoder().decode(RestPeriod.self, from: data)
    }

    static func end(
        id: String? = nil,
        endDay: String = today,
        dbPath: String = DB.readPath()
    ) throws -> RestPeriod {
        let raw = try endRestMode(dbPath: dbPath, id: id, endDay: endDay)
        guard let data = raw.data(using: .utf8) else {
            throw NSError(domain: "io.merida.openoura.restmode", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid response from core."])
        }
        return try JSONDecoder().decode(RestPeriod.self, from: data)
    }

    @discardableResult
    static func delete(id: String, dbPath: String = DB.readPath()) throws -> Bool {
        try deleteRestMode(dbPath: dbPath, id: id)
    }
}

// MARK: - Rest Mode Banner & Prompt

/// Calm banner displayed on Today and Readiness while Rest Mode is active.
struct RestModeBanner: View {
    let restMode: RestModeSummary
    let onManage: () -> Void
    @Environment(\.reloadSummary) private var reloadSummary
    @State private var ending = false
    @State private var errorMessage: String?

    var body: some View {
        if restMode.active, let current = restMode.current {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    ObsTag("rest mode active", icon: "bed.double")
                    Spacer(minLength: 8)
                    Text(current.reasonLabel)
                        .font(Obs.mono(12, .semibold))
                        .foregroundStyle(Obs.bad)
                }
                Text("Since \(DayText.short(current.start_day))\(current.note.map { " · \($0)" } ?? "")")
                    .font(Obs.mono(13))
                    .foregroundStyle(Obs.ink)
                Text("Activity and Fitness penalties are paused and personal baselines are protected. Your raw readings remain visible.")
                    .font(Obs.prose(13))
                    .foregroundStyle(Obs.muted)
                    .fixedSize(horizontal: false, vertical: true)
                if let errorMessage {
                    Text(errorMessage)
                        .font(Obs.prose(12))
                        .foregroundStyle(Obs.alert)
                }
                HStack(spacing: 10) {
                    Button {
                        ending = true
                        errorMessage = nil
                        let periodId = current.id
                        Task {
                            do {
                                _ = try await Task.detached {
                                    try RestModeClient.end(id: periodId)
                                }.value
                                ending = false
                                reloadSummary()
                            } catch {
                                ending = false
                                errorMessage = error.localizedDescription
                            }
                        }
                    } label: {
                        ActionLabel(title: ending ? "Ending…" : "End Rest Mode", prominent: true, minHeight: 34)
                    }
                    .glassButton(prominent: true)
                    .disabled(ending)

                    Button(action: onManage) {
                        ActionLabel(title: "Manage", minHeight: 34)
                    }
                    .glassButton()
                }
            }
            .obsCard()
            .accessibilityElement(children: .contain)
        }
    }
}

/// One-tap prompt shown beneath Symptom Radar when elevated/major signs are detected.
struct RestModePromptCard: View {
    let reason: String?
    let radarDate: String?
    @Environment(\.reloadSummary) private var reloadSummary
    @State private var saving = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(reason ?? "Symptom Radar flagged signs outside your usual range. Enable Rest Mode to pause activity penalties and protect your baselines.")
                .font(Obs.prose(14))
                .foregroundStyle(Obs.ink)
                .fixedSize(horizontal: false, vertical: true)
            if let errorMessage {
                Text(errorMessage)
                    .font(Obs.prose(12))
                    .foregroundStyle(Obs.alert)
            }
            Button {
                saving = true
                errorMessage = nil
                let note = radarDate.map { "Symptom Radar (\($0))" } ?? "Symptom Radar"
                let startDay = RestModeClient.today
                Task {
                    do {
                        _ = try await Task.detached {
                            try RestModeClient.start(
                                startDay: startDay,
                                reason: .sick,
                                note: note
                            )
                        }.value
                        saving = false
                        reloadSummary()
                    } catch {
                        saving = false
                        errorMessage = error.localizedDescription
                    }
                }
            } label: {
                ActionLabel(title: saving ? "Enabling…" : "Enable Rest Mode", icon: "bed.double", prominent: true, minHeight: 36)
            }
            .glassButton(prominent: true)
            .disabled(saving)
        }
        .obsCard()
    }
}

// MARK: - Rest Mode Manager Screen

struct RestModeControlsView: View {
    let initial: RestModeSummary?
    var onChanged: (() -> Void)? = nil
    @Environment(\.reloadSummary) private var reloadSummary
    @State private var history: [RestPeriod] = []
    @State private var startDate = Date()
    @State private var useEndDate = false
    @State private var endDate = Date()
    @State private var reason: RestModeReason = .sick
    @State private var note = ""
    @State private var busy = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    var body: some View {
        ZStack {
            Obs.canvas
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 12) {
                        ObsTag("log rest period", icon: "bed.double")
                        Text("Pause Activity and Fitness grade penalties while recovering, injured, traveling, or resting. Rest days are excluded from your personal baselines.")
                            .font(Obs.prose(13))
                            .foregroundStyle(Obs.muted)
                            .fixedSize(horizontal: false, vertical: true)

                        DatePicker("Start date", selection: $startDate, displayedComponents: .date)
                            .font(Obs.prose(15))
                            .onChange(of: startDate) { _, newStart in
                                if endDate < newStart { endDate = newStart }
                            }
                        Toggle("Set end date", isOn: $useEndDate)
                            .font(Obs.prose(15))
                        if useEndDate {
                            DatePicker("End date", selection: $endDate, in: startDate..., displayedComponents: .date)
                                .font(Obs.prose(15))
                        }
                        Picker("Reason", selection: $reason) {
                            ForEach(RestModeReason.allCases) { item in
                                Text(item.label).tag(item)
                            }
                        }
                        .pickerStyle(.segmented)
                        TextField("Optional note (e.g. cold, travel)", text: $note)
                            .font(Obs.prose(15))
                            .textFieldStyle(.roundedBorder)

                        if let statusMessage {
                            Text(statusMessage).font(Obs.prose(13)).foregroundStyle(Obs.good)
                        }
                        if let errorMessage {
                            Text(errorMessage).font(Obs.prose(13)).foregroundStyle(Obs.alert)
                        }

                        Button(action: savePeriod) {
                            ActionLabel(title: busy ? "Saving…" : "Save Rest Mode", icon: "checkmark", prominent: true, minHeight: 38)
                        }
                        .glassButton(prominent: true)
                        .disabled(busy)
                    }
                    .obsCard()

                    VStack(alignment: .leading, spacing: 12) {
                        ObsTag("history", icon: "clock.arrow.circlepath")
                        if history.isEmpty {
                            Text("No rest periods recorded yet.")
                                .font(Obs.prose(14))
                                .foregroundStyle(Obs.muted)
                        } else {
                            ForEach(history) { period in
                                periodRow(period)
                                if period.id != history.last?.id { ObsRule() }
                            }
                        }
                    }
                    .obsCard()
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
        }
        .navigationTitle("Rest Mode")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .onAppear {
            if let initial {
                history = initial.history
            } else {
                reloadLocalState()
            }
        }
    }

    private func periodRow(_ period: RestPeriod) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(period.reasonLabel)
                    .font(Obs.prose(15, .semibold))
                    .foregroundStyle(Obs.ink)
                if period.isOngoing {
                    Text("Active")
                        .font(Obs.mono(11, .semibold))
                        .foregroundStyle(Obs.bad)
                }
                Spacer()
                Text("\(period.start_day) → \(period.end_day ?? "ongoing")")
                    .font(Obs.mono(12))
                    .foregroundStyle(Obs.muted)
            }
            if let note = period.note, !note.isEmpty {
                Text(note).font(Obs.prose(13)).foregroundStyle(Obs.ink2)
            }
            HStack(spacing: 10) {
                if period.isOngoing {
                    Button("End today") {
                        endPeriod(period.id)
                    }
                    .font(Obs.prose(13, .medium))
                    .foregroundStyle(Obs.ink)
                    .disabled(busy)
                }
                Spacer()
                Button("Delete", role: .destructive) {
                    deletePeriod(period.id)
                }
                .font(Obs.prose(13, .medium))
                .foregroundStyle(Obs.alert)
                .disabled(busy)
            }
        }
        .padding(.vertical, 4)
    }

    private func notifyChanged() {
        reloadLocalState()
        onChanged?()
        reloadSummary()
    }

    private func reloadLocalState() {
        let path = DB.readPath()
        let tz = Int64((Double(TimeZone.current.secondsFromGMT()) / 3600).rounded())
        let raw = restModeJson(dbPath: path, tzOffset: tz)
        if let data = raw.data(using: .utf8),
           let state = try? JSONDecoder().decode(RestModeSummary.self, from: data) {
            history = state.history
        }
    }

    private func savePeriod() {
        busy = true
        statusMessage = nil
        errorMessage = nil
        let startStr = RestModeClient.ymd(startDate)
        let endStr = useEndDate ? RestModeClient.ymd(endDate) : nil
        let chosenReason = reason
        let noteText = note
        Task {
            do {
                _ = try await Task.detached {
                    try RestModeClient.start(
                        startDay: startStr,
                        endDay: endStr,
                        reason: chosenReason,
                        note: noteText
                    )
                }.value
                busy = false
                note = ""
                useEndDate = false
                statusMessage = "Saved Rest Mode period."
                notifyChanged()
            } catch {
                busy = false
                errorMessage = error.localizedDescription
            }
        }
    }

    private func endPeriod(_ id: String) {
        busy = true
        statusMessage = nil
        errorMessage = nil
        Task {
            do {
                _ = try await Task.detached {
                    try RestModeClient.end(id: id)
                }.value
                busy = false
                statusMessage = "Rest Mode ended."
                notifyChanged()
            } catch {
                busy = false
                errorMessage = error.localizedDescription
            }
        }
    }

    private func deletePeriod(_ id: String) {
        busy = true
        statusMessage = nil
        errorMessage = nil
        Task {
            do {
                _ = try await Task.detached {
                    try RestModeClient.delete(id: id)
                }.value
                busy = false
                statusMessage = "Deleted rest period."
                notifyChanged()
            } catch {
                busy = false
                errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Circadian & Regularity Home Card + Detail Screen

/// Compact Today card summarizing SRI, adaptive bedtime window, social jetlag, and mini 14-night bars.
struct CircadianHomeCard: View {
    let circadian: CircadianSummary
    let open: (AppRoute) -> Void

    var body: some View {
        Button { open(.circadian) } label: {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    ObsTag("circadian & regularity", icon: "clock")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Obs.trace)
                        .accessibilityHidden(true)
                }

                HStack(alignment: .center, spacing: 14) {
                    Text(circadian.sri.available ? (circadian.sri.grade ?? "–") : "–")
                        .font(Obs.prose(40, .bold))
                        .foregroundStyle(Obs.grade(circadian.sri.available ? circadian.sri.grade : nil))
                        .frame(minWidth: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        if circadian.sri.available, let score = circadian.sri.score {
                            Text("\(Int(score.rounded())) / 100")
                                .font(Obs.mono(20, .semibold))
                                .foregroundStyle(Obs.ink)
                            Text("Sleep Regularity Index · \(circadian.sri.pairs) pairs")
                                .font(Obs.prose(13))
                                .foregroundStyle(Obs.muted)
                        } else {
                            Text("\(circadian.sri.pairs) of \(circadian.sri.min_pairs) pairs")
                                .font(Obs.mono(17, .medium))
                                .foregroundStyle(Obs.ink2)
                            Text("Needs 5 consecutive night pairs for SRI")
                                .font(Obs.prose(13))
                                .foregroundStyle(Obs.muted)
                        }
                    }
                    Spacer(minLength: 0)
                }

                HStack(spacing: 12) {
                    miniStat("Bedtime", circadian.bedtime_window.available
                             ? "\(circadian.bedtime_window.start_hm ?? "–")–\(circadian.bedtime_window.end_hm ?? "–")"
                             : "–")
                    miniStat("Social jetlag", CircadianSummary.signedMinutesText(circadian.consistency.social_jetlag_min))
                    miniStat("Tₘᵢₙ nadir", circadian.temp_nadir.available ? (circadian.temp_nadir.median_hm ?? "–") : "–")
                }

                if !circadian.schedule.isEmpty {
                    SleepScheduleChart(circadian: circadian, compact: true)
                        .frame(height: CGFloat(max(24, circadian.schedule.count * 7)))
                }
            }
            .obsCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Circadian and regularity")
        .accessibilityValue(accessibilityText)
        .accessibilityHint("Shows sleep regularity, schedule consistency, social jetlag, and bedtime window")
    }

    private func miniStat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(Obs.prose(12)).foregroundStyle(Obs.muted)
            Text(value).font(Obs.mono(13, .medium)).foregroundStyle(Obs.ink)
                .lineLimit(1).minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var accessibilityText: String {
        var parts: [String] = []
        if circadian.sri.available, let score = circadian.sri.score {
            parts.append("SRI grade \(circadian.sri.grade ?? ""), \(Int(score.rounded()))")
        } else {
            parts.append("SRI building baseline")
        }
        if circadian.bedtime_window.available,
           let s = circadian.bedtime_window.start_hm,
           let e = circadian.bedtime_window.end_hm {
            parts.append("Recommended bedtime \(s) to \(e)")
        }
        if let sjl = circadian.consistency.social_jetlag_min {
            parts.append("Social jetlag \(CircadianSummary.signedMinutesText(sjl))")
        }
        return parts.joined(separator: ", ")
    }
}

/// 14-night sleep schedule bars aligned by local clock hour (`Canvas`, zero third-party deps).
struct SleepScheduleChart: View {
    let circadian: CircadianSummary
    var compact: Bool = false

    var body: some View {
        let axis = circadian.scheduleAxis
        let span = max(1.0, axis.maxHour - axis.minHour)
        let rows = circadian.schedule
        VStack(spacing: compact ? 4 : 6) {
            Canvas { ctx, size in
                let labelWidth: CGFloat = compact ? 0 : 44
                let plotWidth = max(1, size.width - labelWidth)
                let count = max(1, rows.count)
                let gap: CGFloat = compact ? 2 : 4
                let barH = max(3, (size.height - gap * CGFloat(count - 1)) / CGFloat(count))
                let xOf = { (hr: Double) -> CGFloat in
                    let f = min(1, max(0, (hr - axis.minHour) / span))
                    return labelWidth + plotWidth * CGFloat(f)
                }

                // Vertical 4-hour guide lines
                var guideHour = ceil(axis.minHour / 4.0) * 4.0
                while guideHour <= axis.maxHour {
                    let gx = xOf(guideHour)
                    var path = Path()
                    path.move(to: CGPoint(x: gx, y: 0))
                    path.addLine(to: CGPoint(x: gx, y: size.height))
                    ctx.stroke(path, with: .color(Obs.rule), lineWidth: 0.75)
                    guideHour += 4.0
                }

                // Habitual midpoint dashed line
                if let midMin = circadian.consistency.midpoint_min {
                    var mh = midMin / 60.0
                    if mh < 12.0 { mh += 24.0 }
                    if mh >= axis.minHour && mh <= axis.maxHour {
                        let mx = xOf(mh)
                        var midPath = Path()
                        midPath.move(to: CGPoint(x: mx, y: 0))
                        midPath.addLine(to: CGPoint(x: mx, y: size.height))
                        ctx.stroke(midPath, with: .color(Obs.good.opacity(0.75)),
                                   style: StrokeStyle(lineWidth: 1.2, dash: [3, 3]))
                    }
                }

                // Night bars
                for (i, row) in rows.enumerated() {
                    let y = CGFloat(i) * (barH + gap)
                    if !compact {
                        let shortDate = Text(String(row.date.suffix(5)))
                            .font(Obs.mono(10))
                            .foregroundColor(Obs.muted)
                        ctx.draw(shortDate, at: CGPoint(x: 0, y: y + barH / 2), anchor: .leading)
                    }
                    let x1 = xOf(row.start_hour)
                    let x2 = xOf(row.end_hour)
                    let rect = CGRect(x: x1, y: y, width: max(3, x2 - x1), height: barH)
                    let color: Color = row.is_rest_day ? Obs.bad.opacity(0.55)
                        : (row.is_weekend ? Obs.rem.opacity(0.85) : Obs.deep.opacity(0.88))
                    ctx.fill(Path(roundedRect: rect, cornerRadius: barH / 2), with: .color(color))
                }
            }
            if !compact {
                HStack {
                    Text(CircadianSummary.clockLabel(forUnwrappedHour: axis.minHour))
                    Spacer()
                    Text(CircadianSummary.clockLabel(forUnwrappedHour: (axis.minHour + axis.maxHour) / 2))
                    Spacer()
                    Text(CircadianSummary.clockLabel(forUnwrappedHour: axis.maxHour))
                }
                .font(Obs.mono(11))
                .foregroundStyle(Obs.muted)
                .padding(.leading, 44)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Sleep schedule over the last \(rows.count) nights")
        .accessibilityValue(circadian.consistency.midpoint_hm.map { "Habitual midpoint \($0)" } ?? "")
    }
}

/// Full-page Circadian & Sleep Regularity screen pushed from Today.
struct CircadianDetailView: View {
    let circadian: CircadianSummary

    private var sriScores: [Double] { circadian.sri.history.map(\.score) }
    private var nadirMinutes: [Double] {
        circadian.temp_nadir.history.map { $0.minute_of_day < 720 ? $0.minute_of_day + 1440 : $0.minute_of_day }
    }

    var body: some View {
        ZStack {
            Obs.canvas
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if circadian.sri.available {
                        GradeHero(
                            grade: circadian.sri.grade,
                            score: circadian.sri.score,
                            title: "Sleep regularity (SRI)",
                            detail: "\(circadian.sri.pairs) consecutive pairs · \(circadian.sri.resolution_min)-min epochs"
                        )
                        .padding(.horizontal, 8)
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            ObsTag("sleep regularity (SRI)", icon: "clock")
                            Text("\(circadian.sri.pairs) of \(circadian.sri.min_pairs) consecutive day pairs recorded.")
                                .font(Obs.prose(15))
                                .foregroundStyle(Obs.ink2)
                        }
                        .obsCard()
                    }

                    // Tonight's adaptive bedtime window
                    VStack(alignment: .leading, spacing: 10) {
                        ObsTag("adaptive bedtime window", icon: "moon.stars")
                        if circadian.bedtime_window.available {
                            Text("\(circadian.bedtime_window.start_hm ?? "–") – \(circadian.bedtime_window.end_hm ?? "–")")
                                .font(Obs.mono(28, .semibold))
                                .foregroundStyle(Obs.ink)
                            ObsStat(label: "target wake", value: circadian.bedtime_window.target_wake_hm ?? "–")
                            ObsStat(label: "sleep need", value: String(format: "%.2f h", circadian.bedtime_window.sleep_need_h))
                            if circadian.bedtime_window.debt_shift_min > 0 {
                                ObsStat(label: "debt adjustment", value: "−\(circadian.bedtime_window.debt_shift_min) min", accent: Obs.bad)
                            }
                        }
                        if let reason = circadian.bedtime_window.reason {
                            Text(reason).font(Obs.prose(13)).foregroundStyle(Obs.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .obsCard()

                    // 14-night sleep schedule consistency chart
                    if !circadian.schedule.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            ObsTag("sleep schedule (\(circadian.schedule.count) nights)", icon: "calendar")
                            SleepScheduleChart(circadian: circadian, compact: false)
                                .frame(height: CGFloat(max(96, circadian.schedule.count * 20)))
                            Text("Blue = weekday · purple = weekend (Fri/Sat night) · amber = Rest Mode · dashed = habitual midpoint.")
                                .font(Obs.prose(12))
                                .foregroundStyle(Obs.muted)
                        }
                        .obsCard()
                    }

                    // Circular midpoint & Social Jetlag
                    VStack(alignment: .leading, spacing: 10) {
                        ObsTag("consistency & social jetlag", icon: "arrow.left.and.right")
                        ObsStat(label: "circular midpoint", value: circadian.consistency.midpoint_hm ?? "–")
                        ObsStat(label: "bedtime variability", value: circadian.consistency.bedtime_sd_min.map { "±\(Int($0.rounded())) min" } ?? "–")
                        ObsStat(label: "wake variability", value: circadian.consistency.wake_sd_min.map { "±\(Int($0.rounded())) min" } ?? "–")
                        ObsStat(label: "social jetlag", value: CircadianSummary.signedMinutesText(circadian.consistency.social_jetlag_min))
                        if let wd = circadian.consistency.weekday_midpoint_hm,
                           let we = circadian.consistency.weekend_midpoint_hm {
                            ObsStat(label: "weekday / weekend", value: "\(wd) / \(we)")
                        }
                    }
                    .obsCard()

                    // Nocturnal skin-temperature nadir (circadian phase proxy)
                    VStack(alignment: .leading, spacing: 10) {
                        ObsTag("temperature nadir (Tₘᵢₙ)", icon: "thermometer.medium")
                        if circadian.temp_nadir.available {
                            HStack(alignment: .firstTextBaseline) {
                                Text(circadian.temp_nadir.median_hm ?? "–")
                                    .font(Obs.mono(26, .semibold))
                                    .foregroundStyle(Obs.ink)
                                Spacer()
                                if let drift = circadian.temp_nadir.drift_min {
                                    Text("\(CircadianSummary.signedMinutesText(drift)) drift")
                                        .font(Obs.mono(13))
                                        .foregroundStyle(Obs.muted)
                                }
                            }
                            if nadirMinutes.count > 1 {
                                Sparkline(series: nadirMinutes, accent: Obs.temperature)
                                    .frame(height: 36)
                            }
                        } else {
                            Text("\(circadian.temp_nadir.valid_nights) of \(circadian.temp_nadir.min_nights) nights with nocturnal skin-temperature coverage.")
                                .font(Obs.prose(14))
                                .foregroundStyle(Obs.ink2)
                        }
                        if let note = circadian.temp_nadir.note {
                            Text(note).font(Obs.prose(12)).foregroundStyle(Obs.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .obsCard()

                    if sriScores.count > 1 {
                        VStack(alignment: .leading, spacing: 10) {
                            ObsTag("SRI 14-day trend", icon: "chart.line.uptrend.xyaxis")
                            Sparkline(series: sriScores, accent: Obs.grade(circadian.sri.grade))
                                .frame(height: 40)
                        }
                        .obsCard()
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
        }
        .navigationTitle("Circadian")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
    }
}
