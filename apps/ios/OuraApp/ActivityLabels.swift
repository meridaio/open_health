import SwiftUI

// Activities the detector found, and the wearer's say on what they were.
// Mirror of `openActDetail` in dashboard/web/app.js; both edit through
// `oura_summary::activity_labels`, whose answers teach the detector.

/// One entry of the summary's `activity` or `activity_dismissed`.
struct ActivitySession: Codable, Identifiable, Hashable {
    var start_unix: Int64
    var end_unix: Int64
    var start: String            // "YYYY-MM-DD HH:MM" on the summary's clock
    var end: String              // "HH:MM"
    var duration_min: Int
    var label: String
    var status: String?          // "detected" | "confirmed"; nil when dismissed
    var label_confidence: Double?
    var learned: Bool?           // the wearer's earlier answers changed the name
    var avg_hr: Double?
    var avg_met: Double?
    var active_kcal: Double?

    var id: Int64 { start_unix }
    var day: String { String(start.prefix(10)) }
    var startHM: String { String(start.suffix(5)) }
    var isConfirmed: Bool { status == "confirmed" }
    var title: String { label.prefix(1).uppercased() + label.dropFirst() }
    var startDate: Date { Date(timeIntervalSince1970: Double(start_unix)) }
    var endDate: Date { Date(timeIntervalSince1970: Double(end_unix)) }

    var symbol: String {
        let name = label.lowercased()
        let known: [(String, String)] = [
            ("run", "figure.run"), ("walk", "figure.walk"), ("hik", "figure.hiking"), ("cycl", "figure.outdoor.cycle"),
            ("swim", "figure.pool.swim"), ("yoga", "figure.yoga"), ("pilates", "figure.pilates"),
            ("strength", "figure.strengthtraining.traditional"), ("tennis", "figure.tennis"), ("padel", "figure.tennis"),
            ("football", "figure.soccer"), ("soccer", "figure.soccer"), ("basketball", "figure.basketball"),
            ("climb", "figure.climbing"), ("row", "figure.rower"), ("elliptical", "figure.elliptical"),
            ("machine", "figure.elliptical"), ("sport", "sportscourt"), ("house", "house"),
        ]
        return known.first { name.contains($0.0) }?.1 ?? "figure.mixed.cardio"
    }
}

enum ActivityLabels {
    struct Failed: LocalizedError {
        let errorDescription: String?
    }

    /// Say what a span was. `replacing` is the span it had before its edges moved.
    static func save(_ label: String, from start: Date, to end: Date, replacing: ActivitySession? = nil,
                     dbPath: String = DB.url.path) throws {
        var edit: [String: Any] = ["label": label]
        if let replacing { edit["replaces"] = [replacing.start_unix, replacing.end_unix] }
        try send(edit, start: Int64(start.timeIntervalSince1970), end: Int64(end.timeIntervalSince1970), dbPath: dbPath)
    }

    static func dismiss(_ session: ActivitySession) throws {
        try send(["label": "none"], start: session.start_unix, end: session.end_unix, dbPath: DB.url.path)
    }

    /// Forget what was said about a span.
    static func reset(start: Int64, end: Int64, dbPath: String = DB.url.path) throws {
        try send(["reset": true], start: start, end: end, dbPath: dbPath)
    }

    /// A workout recorded on the phone needs no guessing: it is an answer already.
    static func learn(from workout: PersonalWorkout) {
        try? save(workout.sport == .run ? "running" : "swimming", from: workout.startDate, to: workout.endDate)
    }

    static func forget(_ workout: PersonalWorkout) {
        try? reset(start: Int64(workout.startUnix), end: Int64(workout.endUnix))
    }

    private static func send(_ edit: [String: Any], start: Int64, end: Int64, dbPath: String) throws {
        var edit = edit
        edit["start_unix"] = start
        edit["end_unix"] = end
        let json = String(decoding: try JSONSerialization.data(withJSONObject: edit), as: UTF8.self)
        let reply = setActivityLabel(dbPath: dbPath, editJson: json)
        let result = try? JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any]
        guard result?["ok"] as? Bool == true else {
            throw Failed(errorDescription: result?["error"] as? String ?? "Could not save the activity.")
        }
    }
}

/// The day's activities, each of which can be corrected, and a way to add a missed one.
struct ActivityList: View {
    let s: Summary
    let day: String
    @Environment(\.reloadSummary) private var reloadSummary
    @State private var editing: Edit?

    private enum Edit: Identifiable {
        case add
        case change(ActivitySession)
        var id: Int64 {
            if case .change(let session) = self { return session.id }
            return -1
        }
        var session: ActivitySession? {
            if case .change(let session) = self { return session }
            return nil
        }
    }

    var body: some View {
        let found = s.activity.filter { $0.day == day }
        let dismissed = s.activity_dismissed.filter { $0.day == day }

        VStack(alignment: .leading, spacing: 14) {
            Rule("Activities")
            if found.isEmpty {
                Text("No activities detected this day.").font(.footnote).foregroundStyle(Obs.muted)
            }
            ForEach(found) { session in
                Button { editing = .change(session) } label: { row(session) }
                    .buttonStyle(.plain)
                    .accessibilityHint("Shows details and lets you correct it")
            }
            ForEach(dismissed) { session in
                HStack {
                    Text("\(session.startHM)–\(session.end) marked as not an activity")
                        .font(.footnote).foregroundStyle(Obs.muted)
                    Spacer()
                    Button("Undo") {
                        try? ActivityLabels.reset(start: session.start_unix, end: session.end_unix)
                        reloadSummary()
                    }
                    .font(.footnote)
                }
            }
            Button { editing = .add } label: {
                Label("Add activity", systemImage: "plus")
                    .font(Obs.prose(14, .medium))
                    .foregroundStyle(Obs.ink)
            }
            .glassButton()
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(item: $editing) { edit in
            ActivityEditor(day: day, session: edit.session, names: s.activity_names, onChange: reloadSummary)
        }
    }

    private func row(_ session: ActivitySession) -> some View {
        HStack(spacing: 12) {
            Image(systemName: session.symbol).font(.body).foregroundStyle(Obs.chart).frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(session.title).font(.callout.weight(.medium)).foregroundStyle(Obs.ink)
                    if session.isConfirmed {
                        Image(systemName: "checkmark").font(.caption2.weight(.semibold)).foregroundStyle(Obs.good)
                            .accessibilityLabel("confirmed by you")
                    }
                }
                Text("\(session.startHM)–\(session.end)").font(Obs.mono(11)).foregroundStyle(Obs.ink2)
            }
            Spacer()
            Text("\(session.duration_min) min").font(Obs.mono(13, .medium)).foregroundStyle(Obs.ink).monospacedDigit()
            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(Obs.muted)
        }
        .contentShape(Rectangle())
    }
}

/// Details of one activity and the wearer's answer; without a session it adds one.
struct ActivityEditor: View {
    let session: ActivitySession?
    let names: [String]
    let onChange: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var start: Date
    @State private var end: Date
    @State private var error: String?

    init(day: String, session: ActivitySession?, names: [String], onChange: @escaping () -> Void) {
        self.session = session
        self.names = names
        self.onChange = onChange
        let noon = Self.noon(of: day)
        _name = State(initialValue: session?.title ?? "")
        _start = State(initialValue: session?.startDate ?? noon)
        _end = State(initialValue: session?.endDate ?? noon.addingTimeInterval(1800))
    }

    static func noon(of day: String) -> Date {
        let p = day.split(separator: "-").compactMap { Int($0) }
        guard p.count == 3 else { return Date() }
        return Calendar.current.date(from: DateComponents(year: p[0], month: p[1], day: p[2], hour: 12)) ?? Date()
    }

    private var edited: Bool {
        guard let session else { return true }
        return name != session.title || start != session.startDate || end != session.endDate
    }
    private var action: String {
        guard let session else { return "Add" }
        return session.isConfirmed || edited ? "Save" : "Confirm"
    }

    var body: some View {
        NavigationStack {
            Form {
                if let session {
                    Section {
                        fact("Duration", "\(session.duration_min) min")
                        if let v = session.active_kcal { fact("Active calories", "\(Int(v.rounded())) kcal") }
                        if let v = session.avg_hr { fact("Average heart rate", "\(Int(v.rounded())) bpm") }
                        if let v = session.avg_met { fact("Average effort", String(format: "%.1f MET", v)) }
                        if !session.isConfirmed, let v = session.label_confidence {
                            fact("Confidence", "\(Int((v * 100).rounded()))%")
                        }
                    } footer: {
                        if session.learned == true { Text("Named from your earlier answers.") }
                    }
                }
                Section {
                    HStack {
                        TextField("Activity", text: $name)
                            .textInputAutocapitalization(.sentences)
                        Menu {
                            ForEach(names, id: \.self) { option in
                                Button(option.prefix(1).uppercased() + option.dropFirst()) {
                                    name = option.prefix(1).uppercased() + option.dropFirst()
                                }
                            }
                        } label: {
                            Image(systemName: "chevron.up.chevron.down")
                        }
                        .accessibilityLabel("Choose an activity")
                    }
                    DatePicker("Start", selection: $start)
                    DatePicker("End", selection: $end, in: start...)
                } header: {
                    Text(session == nil ? "What did you do?" : "Is this right?")
                } footer: {
                    Text(error ?? "Your answers teach the detector. It uses them the next time something looks alike.")
                        .foregroundStyle(error == nil ? Obs.muted : Obs.alert)
                }
                if let session {
                    Section {
                        if session.isConfirmed {
                            Button("Remove my answer", role: .destructive) {
                                commit { try ActivityLabels.reset(start: session.start_unix, end: session.end_unix) }
                            }
                        } else {
                            Button("Not an activity", role: .destructive) {
                                commit { try ActivityLabels.dismiss(session) }
                            }
                        }
                    }
                }
            }
            .navigationTitle(session?.title ?? "Add activity")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action) {
                        commit { try ActivityLabels.save(name, from: start, to: end, replacing: session) }
                    }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    private func fact(_ title: String, _ value: String) -> some View {
        LabeledContent(title) { Text(value).monospacedDigit() }
    }

    private func commit(_ change: () throws -> Void) {
        do {
            try change()
            onChange()
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
