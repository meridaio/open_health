import SwiftUI
import MapKit

// Personal Run & Swim tracking UI, styled in the app's Obs palette.
// Outdoor runs use live iPhone GPS and indoor runs just a timer, both with a post-sync
// ring HR/MET overlay; swims are logged post-swim (since only the Gen 4 ring goes in
// the water) and overlaid with ring vitals on sync.

struct WorkoutsHomeSection: View {
    let workouts: [PersonalWorkout]
    let onOpenAll: () -> Void
    let onSelect: (PersonalWorkout) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Workouts").font(Obs.prose(17, .semibold)).foregroundStyle(Obs.ink)
            VStack(spacing: 0) {
                ForEach(workouts.prefix(3)) { workout in
                    Button { onSelect(workout) } label: { WorkoutListRow(workout: workout) }
                        .buttonStyle(.plain)
                    Rectangle().fill(Obs.rule).frame(height: 1)
                }
                Button(action: onOpenAll) {
                    HStack {
                        Text("All workouts").font(Obs.prose(15)).foregroundStyle(Obs.ink)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold)).foregroundStyle(Obs.trace)
                    }
                    .padding(.top, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .obsCard()
    }
}

struct WorkoutListRow: View {
    let workout: PersonalWorkout
    @AppStorage(UnitSystem.storageKey) private var units: UnitSystem = .deviceDefault
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: workout.sport.symbol)
                .font(.system(size: 16))
                .foregroundStyle(Obs.ink2)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(workout.label)
                        .font(Obs.mono(13, .medium))
                        .foregroundStyle(Obs.ink)
                    if let dist = workout.formattedDistance(units: units) {
                        Text("· \(dist)")
                            .font(Obs.mono(12, .medium))
                            .foregroundStyle(Obs.ink2)
                    }
                }
                Text("\(DayText.short(workout.dayYMD)) · \(workout.startHM)")
                    .font(Obs.mono(12))
                    .foregroundStyle(Obs.muted)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 3) {
                Text(workout.formattedDuration)
                    .font(Obs.mono(13, .medium))
                    .foregroundStyle(Obs.ink)
                    .monospacedDigit()
                if let pace = workout.formattedPace(units: units) {
                    Text(pace)
                        .font(Obs.mono(12))
                        .foregroundStyle(Obs.muted)
                        .monospacedDigit()
                }
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 11))
                .foregroundStyle(Obs.trace)
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }
}

struct WorkoutsListView: View {
    let onStartRun: () -> Void
    let onLogSwim: () -> Void
    @Environment(\.reloadSummary) private var reloadSummary
    @State private var filter: WorkoutSport? = nil
    @State private var workouts: [PersonalWorkout] = []

    private func reload() {
        workouts = WorkoutStore.shared.list(sport: filter, limit: 500)
    }

    private var emptyTitle: String {
        switch filter {
        case .run: return "No runs yet"
        case .swim: return "No swims yet"
        case nil: return "No workouts yet"
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    Button(action: onStartRun) {
                        ActionLabel(title: "Start run", icon: "figure.run", prominent: true)
                    }
                    .glassButton(prominent: true)

                    Button(action: onLogSwim) {
                        ActionLabel(title: "Log swim", icon: "figure.pool.swim")
                    }
                    .glassButton()
                }

                Picker("Filter", selection: $filter) {
                    Text("All").tag(WorkoutSport?.none)
                    Text("Runs").tag(WorkoutSport?.some(.run))
                    Text("Swims").tag(WorkoutSport?.some(.swim))
                }
                .pickerStyle(.segmented)
                .onChange(of: filter) { _, _ in reload() }

                if workouts.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: filter == .swim ? "figure.pool.swim" : "figure.run")
                            .font(.system(size: 28))
                            .foregroundStyle(Obs.muted)
                        Text(emptyTitle)
                            .font(Obs.prose(17, .semibold))
                            .foregroundStyle(Obs.ink)
                        Text("Record a run or log a swim after stepping out of the pool.")
                            .font(Obs.prose(14))
                            .foregroundStyle(Obs.muted)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                    .obsCard()
                } else {
                    VStack(spacing: 0) {
                        ForEach(workouts) { w in
                            NavigationLink(value: AppRoute.workoutDetail(w)) {
                                WorkoutListRow(workout: w)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button(role: .destructive) {
                                    try? WorkoutStore.shared.delete(id: w.id)
                                    ActivityLabels.forget(w)
                                    reload()
                                    reloadSummary()
                                } label: {
                                    Label("Delete workout", systemImage: "trash")
                                }
                            }
                            if w.id != workouts.last?.id {
                                Rectangle().fill(Obs.rule).frame(height: 1)
                            }
                        }
                    }
                    .obsCard()
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .background(Obs.canvas)
        .navigationTitle("Workouts")
        .toolbarTitleDisplayMode(.inlineLarge)
        .onAppear(perform: reload)
        .onReceive(NotificationCenter.default.publisher(for: WorkoutStore.didChangeNotification)) { _ in
            reload()
        }
    }
}

// MARK: - Live Run Recorder

struct RunRecorderView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.reloadSummary) private var reloadSummary
    @StateObject private var recorder = RunRecorder()
    @AppStorage(UnitSystem.storageKey) private var units: UnitSystem = .deviceDefault
    @State private var showFinishConfirm = false
    @State private var showDiscardConfirm = false
    @State private var indoor = false
    @State private var indoorDistance = ""
    @State private var runNotes = ""
    @State private var saveError: String?
    @State private var cameraPosition: MapCameraPosition = .userLocation(fallback: .automatic)

    /// The picker's choice until a run starts, then what the recorder is recording.
    private var isIndoor: Bool { recorder.state == .idle ? indoor : recorder.isIndoor }

    private func formatClock(_ sec: Double) -> String {
        let total = max(0, Int(sec.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }

    /// Pace per km or per mi, from the recorder's sec/km.
    private func formatPace(_ secPerKm: Double?) -> String {
        guard let spk = secPerKm, spk.isFinite, spk > 0 else { return "–:––" }
        return formatSplit(spk * units.metersPerDistanceUnit / 1000)
    }

    /// A split's duration is already per km or per mi (the recorder splits in the
    /// active unit), so it's printed as is.
    private func formatSplit(_ seconds: Double) -> String {
        let m = Int(seconds) / 60
        let s = Int(seconds) % 60
        return String(format: "%d:%02d", m, s)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Obs.canvas.ignoresSafeArea()
                VStack(spacing: 16) {
                    if recorder.state == .idle {
                        Picker("Run type", selection: $indoor) {
                            Text("Outdoor").tag(false)
                            Text("Indoor").tag(true)
                        }
                        .pickerStyle(.segmented)
                    }

                    if isIndoor {
                        indoorCard
                    } else {
                        Map(position: $cameraPosition) {
                            UserAnnotation()
                            if recorder.points.count >= 2 {
                                MapPolyline(coordinates: recorder.points.map {
                                    CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon)
                                })
                                .stroke(Obs.good, lineWidth: 4)
                            }
                        }
                        .frame(height: 230)
                        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 26, style: .continuous)
                                .strokeBorder(Obs.rule, lineWidth: 1)
                        )
                    }

                    if let err = (isIndoor ? nil : recorder.locationError) ?? saveError {
                        Text(err)
                            .font(Obs.mono(13))
                            .foregroundStyle(Obs.alert)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    if isIndoor {
                        bigReading(formatClock(recorder.elapsedSeconds), unit: "elapsed")
                    } else {
                        bigReading(String(format: "%.2f", units.distance(recorder.distanceMeters)),
                                   unit: units.distanceUnit)
                        HStack(alignment: .top, spacing: 8) {
                            Readout(value: formatClock(recorder.elapsedSeconds), caption: "time")
                            Readout(value: formatPace(recorder.avgPaceSecPerKm), caption: "pace /\(units.distanceUnit)")
                            Readout(value: formatPace(recorder.currentPaceSecPerKm), caption: "now")
                            Readout(value: units.formatElevation(recorder.elevationGainMeters), caption: "climb")
                        }
                        .obsCard()
                    }

                    if !recorder.splits.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(recorder.splits) { split in
                                    VStack(spacing: 2) {
                                        Text("\(units.distanceUnit) \(split.index)").font(Obs.mono(12)).foregroundStyle(Obs.muted)
                                        Text(formatSplit(split.durationSeconds))
                                            .font(Obs.mono(15, .semibold)).foregroundStyle(Obs.ink)
                                    }
                                    .padding(.horizontal, 14).padding(.vertical, 8)
                                    .background(Obs.panel, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                }
                            }
                        }
                    }

                    Spacer(minLength: 4)

                    // Controls
                    switch recorder.state {
                    case .idle:
                        Button {
                            recorder.start(splitMeters: units.metersPerDistanceUnit, indoor: indoor)
                        } label: {
                            ActionLabel(title: "Start run", icon: "play.fill", prominent: true)
                        }
                        .glassButton(prominent: true)

                    case .running:
                        HStack(spacing: 12) {
                            Button { recorder.pause() } label: { ActionLabel(title: "Pause", icon: "pause.fill") }
                                .glassButton()
                            finishButton
                        }

                    case .paused:
                        HStack(spacing: 12) {
                            Button { recorder.resume() } label: { ActionLabel(title: "Resume", icon: "play.fill") }
                                .glassButton()
                            finishButton
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
            .navigationTitle("Run")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") {
                        if recorder.state == .idle { dismiss() }
                        else { showDiscardConfirm = true }
                    }
                    .foregroundStyle(Obs.ink)
                }
            }
            .onAppear {
                recorder.restoreIndoorRun()
                if recorder.state != .idle { indoor = recorder.isIndoor }
                if !isIndoor { recorder.requestPermission() }
            }
            .alert("Save this run?", isPresented: $showFinishConfirm) {
                if isIndoor {
                    TextField("Treadmill distance (\(units.distanceUnit))", text: $indoorDistance)
                        .keyboardType(.decimalPad)
                }
                TextField(isIndoor ? "Optional notes (incline, shoes, feel)" : "Optional notes (shoes, route, feel)",
                          text: $runNotes)
                Button("Cancel", role: .cancel) {}
                Button("Save run") {
                    do {
                        let distance = isIndoor
                            ? try RunRecorder.indoorDistanceMeters(from: indoorDistance, units: units)
                            : nil
                        _ = try recorder.finish(notes: runNotes, indoorDistanceMeters: distance)
                        BackupManager.shared.triggerAutoBackupIfHome(reason: "run saved")
                        reloadSummary()
                        dismiss()
                    } catch {
                        saveError = error.localizedDescription
                    }
                }
            } message: {
                Text(isIndoor
                     ? "Enter the distance your treadmill shows, or leave it blank to save time only. Ring HR and METs will overlay once you sync."
                     : "Your route and splits will save to workouts.db (separate from ring sync resets and ring exports). Ring HR and METs will overlay once you sync.")
            }
            .alert("Discard active run?", isPresented: $showDiscardConfirm) {
                Button("Keep running", role: .cancel) {}
                Button("Discard", role: .destructive) {
                    recorder.discard()
                    dismiss()
                }
            }
        }
    }

    /// Stop an indoor run's clock right away, so typing the distance doesn't add time.
    private func requestFinish() {
        if recorder.isIndoor { recorder.pause() }
        saveError = nil
        showFinishConfirm = true
    }

    private var indoorCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "figure.run")
                .font(.system(size: 28))
                .foregroundStyle(Obs.ink2)
            Text("Indoor run")
                .font(Obs.serif(18))
                .foregroundStyle(Obs.ink)
        }
        .frame(maxWidth: .infinity)
        .obsCard()
    }

    private var finishButton: some View {
        Button { requestFinish() } label: { ActionLabel(title: "Finish", icon: "stop.fill", prominent: true) }
            .glassButton(prominent: true)
    }

    private func bigReading(_ value: String, unit: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(value).font(Obs.mono(76, .semibold)).foregroundStyle(Obs.ink)
                .lineLimit(1).minimumScaleFactor(0.6)
            Text(unit).font(Obs.prose(20)).foregroundStyle(Obs.muted)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Post-Swim Logger (Ring Only in Water)

struct SwimLogSheet: View {
    enum PoolPreset: String, CaseIterable, Identifiable {
        case yd25 = "25 yd"
        case m25 = "25 m"
        case m50 = "50 m"
        case openWater = "Open water"

        var id: String { rawValue }
        var lengthMeters: Double? {
            switch self {
            case .yd25: return 22.86
            case .m25: return 25.0
            case .m50: return 50.0
            case .openWater: return nil
            }
        }
        var isYards: Bool { self == .yd25 }
    }

    private static let strokes = ["Freestyle", "Mixed", "Breaststroke", "Backstroke", "Butterfly", "Drills"]

    @Environment(\.dismiss) private var dismiss
    @Environment(\.reloadSummary) private var reloadSummary
    @AppStorage(UnitSystem.storageKey) private var units: UnitSystem = .deviceDefault
    @State private var preset: PoolPreset = UnitSystem.current.isMetric ? .m25 : .yd25
    @State private var laps: Int = 40
    /// Open-water distance as typed: meters (metric) or yards (imperial).
    @State private var openWaterDistance: Double = 1000
    @State private var durationMinutes: Int = 30
    @State private var endTime: Date = Date()
    @State private var stroke: String = "Freestyle"
    @State private var notes: String = ""
    @State private var saveError: String?

    private var computedDistanceMeters: Double {
        if let len = preset.lengthMeters {
            return Double(laps) * len
        }
        let perUnit = units.isMetric ? 1.0 : UnitSystem.metersPerYard
        return max(0, openWaterDistance * perUnit)
    }

    private var distanceSummary: String {
        if preset.isYards {
            return "\(laps * 25) yd (\(Int(computedDistanceMeters.rounded())) m)"
        }
        return "\(Int(computedDistanceMeters.rounded())) m"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Venue", selection: $preset) {
                        ForEach(PoolPreset.allCases) { p in
                            Text(p.rawValue).tag(p)
                        }
                    }
                    .pickerStyle(.segmented)

                    if preset.lengthMeters != nil {
                        Stepper("Laps: \(laps)", value: $laps, in: 1...400)
                        HStack {
                            Text("Distance")
                            Spacer()
                            Text(distanceSummary).font(Obs.mono(13)).foregroundStyle(Obs.ink2)
                        }
                    } else {
                        HStack {
                            Text(units.isMetric ? "Distance (m)" : "Distance (yd)")
                            Spacer()
                            TextField(units.isMetric ? "Meters" : "Yards", value: $openWaterDistance, format: .number)
                                .keyboardType(.decimalPad)
                                .multilineTextAlignment(.trailing)
                                .frame(width: 110)
                        }
                    }
                } header: {
                    Text("Pool & distance")
                } footer: {
                    Text("Wear your Gen 4 ring in the water. When you sync afterward, its HR and MET readings automatically attach to this swim's time window.")
                }

                Section("Timing") {
                    Stepper("Duration: \(durationMinutes) min", value: $durationMinutes, in: 1...360)
                    DatePicker("Finished at", selection: $endTime, in: ...Date())
                }

                Section("Details") {
                    Picker("Stroke", selection: $stroke) {
                        ForEach(Self.strokes, id: \.self) { Text($0).tag($0) }
                    }
                    TextField("Notes (sets, paddles, pool temp…)", text: $notes, axis: .vertical)
                        .lineLimit(2...4)
                }

                if let saveError {
                    Section {
                        Text(saveError).foregroundStyle(Obs.alert).font(Obs.mono(12))
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Obs.canvas.ignoresSafeArea())
            .navigationTitle("Log swim")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") { saveSwim() }
                        .fontWeight(.semibold)
                }
            }
        }
    }

    private func saveSwim() {
        let dur = Double(durationMinutes) * 60.0
        let start = endTime.addingTimeInterval(-dur)
        let workout = PersonalWorkout(
            id: UUID().uuidString,
            sport: .swim,
            startUnix: start.timeIntervalSince1970,
            endUnix: endTime.timeIntervalSince1970,
            durationSeconds: dur,
            distanceMeters: computedDistanceMeters > 0 ? computedDistanceMeters : nil,
            elevationGainMeters: nil,
            poolLengthMeters: preset.lengthMeters,
            laps: preset.lengthMeters != nil ? laps : nil,
            stroke: stroke,
            notes: notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : notes.trimmingCharacters(in: .whitespacesAndNewlines),
            createdUnix: Date().timeIntervalSince1970
        )
        do {
            try WorkoutStore.shared.save(workout)
            ActivityLabels.learn(from: workout)
            BackupManager.shared.triggerAutoBackupIfHome(reason: "swim logged")
            reloadSummary()
            dismiss()
        } catch {
            saveError = error.localizedDescription
        }
    }
}

// MARK: - Workout Detail + Oura Ring Vitals Overlay

struct WorkoutDetailView: View {
    let workout: PersonalWorkout
    @Environment(\.dismiss) private var dismiss
    @Environment(\.reloadSummary) private var reloadSummary
    @AppStorage(UnitSystem.storageKey) private var units: UnitSystem = .deviceDefault
    @State private var points: [RoutePoint] = []
    @State private var ringMetrics: RingWorkoutMetrics?
    @State private var loadingRing = false
    @State private var gpxShareURL: URL?
    @State private var confirmDelete = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: workout.sport.symbol)
                        .font(.system(size: 20))
                        .foregroundStyle(Obs.ink)
                    Text(workout.label)
                        .font(Obs.serif(26))
                        .foregroundStyle(Obs.ink)
                    Spacer()
                    Text("\(DayText.short(workout.dayYMD)) · \(workout.startHM)")
                        .font(Obs.mono(13))
                        .foregroundStyle(Obs.muted)
                }

                if workout.sport == .run && points.count >= 2 {
                    Map {
                        MapPolyline(coordinates: points.map {
                            CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon)
                        })
                        .stroke(Obs.good, lineWidth: 4)
                    }
                    .frame(height: 220)
                    .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 26, style: .continuous)
                            .strokeBorder(Obs.rule, lineWidth: 1)
                    )
                }

                // Session stats
                VStack(spacing: 10) {
                    ObsStat(label: "duration", value: workout.formattedDuration)
                    if let dist = workout.formattedDistance(units: units) {
                        ObsStat(label: "distance", value: dist)
                    }
                    if let pace = workout.formattedPace(units: units) {
                        ObsStat(label: "avg pace", value: pace)
                    }
                    if let elev = workout.elevationGainMeters, elev > 0 {
                        ObsStat(label: "elevation gain", value: units.formatElevation(elev))
                    }
                    if let laps = workout.laps {
                        ObsStat(label: "laps", value: "\(laps)")
                    }
                    if let stroke = workout.stroke {
                        ObsStat(label: "stroke", value: stroke)
                    }
                }
                .obsCard()

                if let notes = workout.notes, !notes.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ObsTag("notes", icon: "note.text")
                        Text(notes)
                            .font(Obs.prose(14))
                            .foregroundStyle(Obs.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                // Oura Ring vitals overlay
                ObsRule()
                HStack {
                    ObsTag("from your ring", icon: "waveform.path.ecg")
                    Spacer()
                    Button { loadRingMetrics() } label: {
                        Text(loadingRing ? "Reading…" : "Refresh")
                            .font(Obs.mono(13))
                            .foregroundStyle(Obs.ink2)
                    }
                    .buttonStyle(.plain)
                    .disabled(loadingRing)
                }

                if let m = ringMetrics, m.hasAnySignal {
                    VStack(alignment: .leading, spacing: 12) {
                        if m.hrSeries.count >= 2 {
                            Sparkline(series: m.hrSeries, accent: Obs.alert)
                                .frame(height: 54)
                        }
                        if let avg = m.hr_avg {
                            ObsStat(label: "avg heart rate", value: "\(Int(avg.rounded())) bpm")
                        }
                        if let lo = m.hr_min, let hi = m.hr_max {
                            ObsStat(label: "heart rate range", value: "\(Int(lo.rounded())) – \(Int(hi.rounded())) bpm")
                        }
                        if let met = m.met_avg {
                            ObsStat(label: "avg intensity", value: String(format: "%.1f MET", met))
                        }
                        if let kcal = m.active_kcal {
                            ObsStat(label: "ring active kcal", value: "\(Int(kcal.rounded())) kcal")
                        }
                        if let temp = m.temp_avg_c {
                            ObsStat(label: "skin temp", value: String(format: "%.1f %@", units.temperature(temp), units.temperatureUnit))
                        }
                        if let cov = m.coverage_pct {
                            ObsStat(label: "ring coverage", value: "\(Int(cov.rounded()))%")
                        }
                    }
                    .obsCard()
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("No ring samples in this time window yet.")
                            .font(Obs.mono(12, .medium))
                            .foregroundStyle(Obs.ink)
                        Text("Sync your Gen 4 ring on the Ring tab, then tap Refresh to overlay HR, METs, and skin temperature for this session.")
                            .font(Obs.mono(13))
                            .foregroundStyle(Obs.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .obsCard()
                }

                if workout.sport == .run && !points.isEmpty {
                    Button {
                        exportGPX()
                    } label: {
                        ActionLabel(title: "Export GPX track", icon: "square.and.arrow.up", minHeight: 32)
                    }
                    .glassButton()
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
        }
        .background(Obs.canvas)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(role: .destructive) { confirmDelete = true } label: {
                    Image(systemName: "trash").foregroundStyle(Obs.ink)
                }
                .accessibilityLabel("Delete workout")
            }
        }
        .alert("Delete this workout?", isPresented: $confirmDelete) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                try? WorkoutStore.shared.delete(id: workout.id)
                ActivityLabels.forget(workout)
                reloadSummary()
                dismiss()
            }
        } message: {
            Text("This removes the recorded workout from this iPhone.")
        }
        .onAppear {
            points = WorkoutStore.shared.routePoints(workoutId: workout.id)
            loadRingMetrics()
        }
        .sheet(isPresented: Binding(get: { gpxShareURL != nil }, set: { if !$0 { gpxShareURL = nil } })) {
            if let gpxShareURL { DiagnosticsShare(url: gpxShareURL) }
        }
    }

    private func loadRingMetrics() {
        loadingRing = true
        let w = workout
        DispatchQueue.global(qos: .userInitiated).async {
            let result = WorkoutStore.shared.ringMetrics(for: w)
            DispatchQueue.main.async {
                self.ringMetrics = result
                self.loadingRing = false
            }
        }
    }

    private func exportGPX() {
        let gpx = WorkoutStore.makeGPX(workout: workout, points: points)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("run-\(workout.dayYMD)-\(workout.id.prefix(6)).gpx")
        try? gpx.write(to: url, atomically: true, encoding: .utf8)
        gpxShareURL = url
    }
}
