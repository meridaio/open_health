import SwiftUI

// Tags, Daily Journal, Transparent N-of-1 Impact Analytics & Self-Experiments.
// Data is computed in `crates/oura-summary/src/tags.rs` and persisted beside `oura.db`
// in `tags_journal.json` via `oura-core` UniFFI so both iOS and web share one contract.

enum TagsFormat {
    static let defaultPresets: [TagCatalogItem] = [
        TagCatalogItem(slug: "late_meal", label: "Late meal", builtin: true, count: 0),
        TagCatalogItem(slug: "alcohol", label: "Alcohol", builtin: true, count: 0),
        TagCatalogItem(slug: "caffeine_late", label: "Late caffeine", builtin: true, count: 0),
        TagCatalogItem(slug: "sauna", label: "Sauna", builtin: true, count: 0),
        TagCatalogItem(slug: "magnesium", label: "Magnesium", builtin: true, count: 0),
        TagCatalogItem(slug: "travel", label: "Travel", builtin: true, count: 0),
        TagCatalogItem(slug: "hard_workout", label: "Hard workout", builtin: true, count: 0),
        TagCatalogItem(slug: "stressful_day", label: "Stressful day", builtin: true, count: 0),
        TagCatalogItem(slug: "cold_plunge", label: "Cold plunge", builtin: true, count: 0),
        TagCatalogItem(slug: "sick", label: "Sick", builtin: true, count: 0),
    ]

    static func decimals(forMetricKey key: String) -> Int {
        switch key {
        case "skin_temp_c": return 2
        case "daytime_stress_min": return 0
        default: return 1
        }
    }

    static func signedDelta(_ value: Double?, unit: String, decimals: Int = 1) -> String {
        guard let value, value.isFinite else { return "–" }
        let sign = value > 0 ? "+" : ""
        let number = decimals == 0
            ? String(Int(value.rounded()))
            : String(format: "%.\(decimals)f", value)
        return unit == "%" ? "\(sign)\(number)%" : "\(sign)\(number) \(unit)"
    }

    static func clockString(unix: Int64?, tzHours: Double) -> String? {
        guard let unix, unix > 0 else { return nil }
        let offset = Int64((tzHours * 3600.0).rounded())
        let shifted = unix + offset
        let secOfDay = ((shifted % 86_400) + 86_400) % 86_400
        let h = secOfDay / 3600
        let m = (secOfDay % 3600) / 60
        return String(format: "%02d:%02d", h, m)
    }

    static func confidenceLabel(_ confidence: String) -> String {
        switch confidence {
        case "high": return "High"
        case "medium": return "Medium"
        case "low": return "Low"
        default: return "Building"
        }
    }

    static func confidenceColor(_ confidence: String) -> Color {
        switch confidence {
        case "high": return Obs.good
        case "medium": return Obs.grade("B")
        case "low": return Obs.muted
        default: return Obs.trace
        }
    }

    static func directionColor(_ direction: String) -> Color {
        switch direction {
        case "better": return Obs.good
        case "worse": return Obs.alert
        default: return Obs.muted
        }
    }

    static func progressFraction(elapsed: Int, total: Int) -> Double {
        guard total > 0 else { return 0 }
        return min(1, max(0, Double(elapsed) / Double(total)))
    }

    static func catalog(from summary: Summary) -> [TagCatalogItem] {
        if let items = summary.tags?.catalog, !items.isEmpty { return items }
        return defaultPresets
    }

    static func unixTimestamp(onDay day: String, time: Date, tzHours: Double) -> Int64? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        let tc = Calendar.current.dateComponents([.hour, .minute], from: time)
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0) ?? TimeZone.current
        var dc = DateComponents()
        dc.year = parts[0]
        dc.month = parts[1]
        dc.day = parts[2]
        dc.hour = tc.hour ?? 0
        dc.minute = tc.minute ?? 0
        dc.second = 0
        guard let date = utcCal.date(from: dc) else { return nil }
        return Int64(date.timeIntervalSince1970) - Int64((tzHours * 3600.0).rounded())
    }
}

/// Compact summary card on Today: top tag impacts, active experiment progress, and quick `+ Tag`.
struct TagsHomeCard: View {
    let summary: Summary
    let day: String
    let open: (AppRoute) -> Void
    @Environment(\.reloadSummary) private var reloadSummary
    @State private var showPicker = false

    private var entries: [TagEntry] { summary.tagEntries(forDay: day) }
    private var sufficientImpacts: [TagImpact] {
        (summary.tags?.impacts ?? []).filter(\.sufficient_data)
    }
    private var pendingImpacts: [TagImpact] {
        (summary.tags?.impacts ?? []).filter { !$0.sufficient_data }
    }
    private var activeExperiment: ExperimentSummary? {
        summary.tags?.experiments.first { $0.status == "active" }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Button { open(.tags) } label: {
                    Text("Tags & experiments")
                        .font(Obs.prose(17, .semibold))
                        .foregroundStyle(Obs.ink)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens tag impacts and self-experiments")

                Spacer()

                Button { showPicker = true } label: {
                    Label("Tag", systemImage: "plus")
                        .font(Obs.prose(13, .semibold))
                        .foregroundStyle(Obs.ink)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Obs.rule, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add tag for \(DayText.short(day))")
            }

            if !entries.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(entries) { entry in
                            TagPillView(entry: entry, tzHours: summary.tz ?? 0, onDelete: nil)
                        }
                    }
                }
            }

            Button { open(.tags) } label: {
                VStack(alignment: .leading, spacing: 8) {
                    if sufficientImpacts.isEmpty && pendingImpacts.isEmpty && activeExperiment == nil {
                        Text("Log daily context like Late meal, Alcohol, or Sauna to see honest next-night impacts and run experiments.")
                            .font(Obs.prose(14))
                            .foregroundStyle(Obs.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        ForEach(Array(sufficientImpacts.prefix(2))) { impact in
                            if let best = bestMetric(for: impact) {
                                let dp = TagsFormat.decimals(forMetricKey: best.key)
                                HStack(alignment: .firstTextBaseline) {
                                    Text("\(impact.label) · \(best.label)")
                                        .font(Obs.prose(14))
                                        .foregroundStyle(Obs.ink2)
                                        .lineLimit(1)
                                    Spacer(minLength: 8)
                                    Text(TagsFormat.signedDelta(best.mean_delta, unit: best.unit, decimals: dp))
                                        .font(Obs.mono(13, .semibold))
                                        .foregroundStyle(TagsFormat.directionColor(best.direction))
                                    Text("n=\(best.n)")
                                        .font(Obs.mono(12))
                                        .foregroundStyle(Obs.muted)
                                }
                            }
                        }
                        if sufficientImpacts.isEmpty, let pending = pendingImpacts.first {
                            HStack {
                                Text(pending.label)
                                    .font(Obs.prose(14))
                                    .foregroundStyle(Obs.ink2)
                                Spacer()
                                Text("\(pending.tagged_days)/\(pending.min_samples) nights needed")
                                    .font(Obs.mono(12))
                                    .foregroundStyle(Obs.muted)
                            }
                        }
                        if let exp = activeExperiment {
                            HStack {
                                Text("Exp: \(exp.name)")
                                    .font(Obs.prose(13, .medium))
                                    .foregroundStyle(Obs.ink2)
                                    .lineLimit(1)
                                Spacer()
                                Text("\(exp.elapsed_days)/\(exp.total_days) d")
                                    .font(Obs.mono(12))
                                    .foregroundStyle(Obs.muted)
                            }
                        }
                    }
                    HStack {
                        Text("View impacts & experiments")
                            .font(Obs.prose(13, .medium))
                            .foregroundStyle(Obs.muted)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Obs.trace)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .obsCard()
        .sheet(isPresented: $showPicker) {
            TagPickerSheet(
                day: day,
                tzHours: summary.tz ?? Double(TimeZone.current.secondsFromGMT()) / 3600.0,
                catalog: TagsFormat.catalog(from: summary),
                onSaved: reloadSummary
            )
        }
    }

    private func bestMetric(for impact: TagImpact) -> TagMetricImpact? {
        impact.metrics
            .filter { $0.confidence != "insufficient" && $0.mean_delta != nil }
            .max { abs($0.cohens_d ?? 0) < abs($1.cohens_d ?? 0) }
    }
}

/// Tag pills + `+ Tag` + daily journal note card inside DayReportView.
struct DayJournalSection: View {
    let s: Summary
    let day: String
    @Environment(\.reloadSummary) private var reloadSummary
    @State private var noteText = ""
    @State private var noteStatus: String?
    @State private var savingNote = false
    @State private var showPicker = false
    @State private var actionError: String?

    private var entries: [TagEntry] { s.tagEntries(forDay: day) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Rule("Tags & journal")
                Spacer()
                Button { showPicker = true } label: {
                    Label("Add tag", systemImage: "plus")
                        .font(Obs.prose(13, .semibold))
                        .foregroundStyle(Obs.ink)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Obs.rule, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add tag for \(DayText.short(day))")
            }

            if entries.isEmpty {
                Text("No tags logged for this day.")
                    .font(Obs.prose(14))
                    .foregroundStyle(Obs.muted)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 8)], alignment: .leading, spacing: 8) {
                    ForEach(entries) { entry in
                        TagPillView(entry: entry, tzHours: s.tz ?? 0) {
                            deleteEntry(entry)
                        }
                    }
                }
            }

            ObsRule()

            VStack(alignment: .leading, spacing: 8) {
                Text("Daily note")
                    .font(Obs.prose(14, .semibold))
                    .foregroundStyle(Obs.ink2)
                TextField("How did you feel? Travel, late meal, training…", text: $noteText, axis: .vertical)
                    .lineLimit(2...6)
                    .font(Obs.prose(14))
                    .foregroundStyle(Obs.ink)
                    .padding(10)
                    .background(Obs.rule.opacity(0.6), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .accessibilityLabel("Daily journal note for \(DayText.short(day))")
                HStack {
                    if let actionError {
                        Text(actionError).font(Obs.prose(12)).foregroundStyle(Obs.alert)
                    } else if let noteStatus {
                        Text(noteStatus).font(Obs.prose(12)).foregroundStyle(Obs.good)
                    } else {
                        Text("Tags align to next night's sleep and same-day stress.")
                            .font(Obs.prose(12))
                            .foregroundStyle(Obs.muted)
                    }
                    Spacer()
                    Button(savingNote ? "Saving…" : "Save") { saveNote() }
                        .font(Obs.prose(13, .semibold))
                        .disabled(savingNote)
                }
            }
        }
        .obsCard()
        .onAppear { noteText = s.journalNote(forDay: day) }
        .onChange(of: day) { _, newDay in
            noteText = s.journalNote(forDay: newDay)
            noteStatus = nil
            actionError = nil
        }
        .sheet(isPresented: $showPicker) {
            TagPickerSheet(
                day: day,
                tzHours: s.tz ?? Double(TimeZone.current.secondsFromGMT()) / 3600.0,
                catalog: TagsFormat.catalog(from: s),
                onSaved: reloadSummary
            )
        }
    }

    private func saveNote() {
        savingNote = true
        actionError = nil
        noteStatus = nil
        let dbPath = DB.url.path
        let targetDay = day
        let text = noteText
        Task {
            let result = await Task.detached {
                Result { try saveDailyNote(dbPath: dbPath, day: targetDay, note: text) }
            }.value
            savingNote = false
            switch result {
            case .success:
                noteStatus = "Saved"
                reloadSummary()
            case .failure(let error):
                actionError = error.localizedDescription
            }
        }
    }

    private func deleteEntry(_ entry: TagEntry) {
        let dbPath = DB.url.path
        let entryId = entry.id
        actionError = nil
        Task {
            let result = await Task.detached {
                Result { try deleteTagEntry(dbPath: dbPath, id: entryId) }
            }.value
            switch result {
            case .success:
                reloadSummary()
            case .failure(let error):
                actionError = error.localizedDescription
            }
        }
    }
}

struct TagPillView: View {
    let entry: TagEntry
    let tzHours: Double
    let onDelete: (() -> Void)?

    var body: some View {
        HStack(spacing: 5) {
            Text(entry.label)
                .font(Obs.prose(13, .medium))
                .foregroundStyle(Obs.ink)
                .lineLimit(1)
            if let time = TagsFormat.clockString(unix: entry.timestamp_unix, tzHours: tzHours) {
                Text(time)
                    .font(Obs.mono(11))
                    .foregroundStyle(Obs.muted)
            }
            if let onDelete {
                Button(action: onDelete) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Obs.muted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove \(entry.label)")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Obs.rule, in: Capsule())
        .accessibilityElement(children: onDelete == nil ? .combine : .contain)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        var parts = [entry.label]
        if let time = TagsFormat.clockString(unix: entry.timestamp_unix, tzHours: tzHours) {
            parts.append("at \(time)")
        }
        if let note = entry.note, !note.isEmpty {
            parts.append(note)
        }
        return parts.joined(separator: ", ")
    }
}

struct TagPickerSheet: View {
    let day: String
    let tzHours: Double
    let catalog: [TagCatalogItem]
    let onSaved: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var tagText = ""
    @State private var includeTime = false
    @State private var pickedTime = Date()
    @State private var noteText = ""
    @State private var saving = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Presets") {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 8)], alignment: .leading, spacing: 8) {
                        ForEach(catalog) { item in
                            Button {
                                tagText = item.label
                            } label: {
                                Text(item.label)
                                    .font(Obs.prose(13, tagText == item.label ? .semibold : .regular))
                                    .foregroundStyle(tagText == item.label ? Obs.paper : Obs.ink)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 7)
                                    .padding(.horizontal, 8)
                                    .background(
                                        tagText == item.label ? Obs.ink : Obs.rule,
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }
                Section("Tag details") {
                    TextField("Tag name (e.g. Magnesium)", text: $tagText)
                        .textInputAutocapitalization(.sentences)
                    Toggle("Include time", isOn: $includeTime)
                    if includeTime {
                        DatePicker("Time", selection: $pickedTime, displayedComponents: .hourAndMinute)
                    }
                    TextField("Optional note", text: $noteText, axis: .vertical)
                        .lineLimit(2...4)
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage).font(Obs.prose(13)).foregroundStyle(Obs.alert)
                    }
                }
            }
            .navigationTitle("Tag · \(DayText.short(day))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "Saving…" : "Add") { submit() }
                        .disabled(saving || tagText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .tint(Obs.ink)
    }

    private func submit() {
        let trimmedTag = tagText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTag.isEmpty else { return }
        let trimmedNote = noteText.trimmingCharacters(in: .whitespacesAndNewlines)
        let optNote: String? = trimmedNote.isEmpty ? nil : trimmedNote
        let ts: Int64? = includeTime ? TagsFormat.unixTimestamp(onDay: day, time: pickedTime, tzHours: tzHours) : nil
        let dbPath = DB.url.path
        let targetDay = day
        saving = true
        errorMessage = nil
        Task {
            let result = await Task.detached {
                Result {
                    try addTagEntry(
                        dbPath: dbPath,
                        day: targetDay,
                        tag: trimmedTag,
                        note: optNote,
                        timestampUnix: ts
                    )
                }
            }.value
            saving = false
            switch result {
            case .success:
                onSaved()
                dismiss()
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
    }
}

struct TagsAnalyticsView: View {
    let s: Summary
    @Environment(\.reloadSummary) private var reloadSummary
    @State private var tab: SectionTab = .impacts
    @State private var showNewExperiment = false
    @State private var deleteTarget: ExperimentSummary?
    @State private var actionError: String?

    enum SectionTab: String, CaseIterable {
        case impacts = "Impacts"
        case experiments = "Experiments"
    }

    private var tags: TagsSummary { s.tags ?? TagsSummary() }

    var body: some View {
        ZStack {
            Obs.canvas
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Picker("View", selection: $tab) {
                        ForEach(SectionTab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)

                    if let actionError {
                        Text(actionError)
                            .font(Obs.prose(13))
                            .foregroundStyle(Obs.alert)
                            .padding(.horizontal, 4)
                    }

                    if tab == .impacts {
                        impactsContent
                    } else {
                        experimentsContent
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
        }
        .navigationTitle("Tags & experiments")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showNewExperiment = true
                } label: {
                    Image(systemName: "plus").foregroundStyle(Obs.ink)
                }
                .accessibilityLabel("Start new experiment")
            }
        }
        .sheet(isPresented: $showNewExperiment) {
            ExperimentEditorSheet(catalog: TagsFormat.catalog(from: s), onSaved: reloadSummary)
        }
        .alert("Delete experiment?", isPresented: Binding(
            get: { deleteTarget != nil },
            set: { if !$0 { deleteTarget = nil } }
        )) {
            Button("Cancel", role: .cancel) { deleteTarget = nil }
            Button("Delete", role: .destructive) {
                if let target = deleteTarget { removeExperiment(target) }
            }
        } message: {
            Text("Removes \"\(deleteTarget?.name ?? "")\". Your logged tags stay intact.")
        }
    }

    @ViewBuilder private var impactsContent: some View {
        if tags.impacts.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Rule("No tags logged yet")
                Text("Use + Tag on Today or inside any Day Report to record evening habits and daytime context. Impacts appear after at least \(tags.min_samples) paired nights.")
                    .font(Obs.prose(14))
                    .foregroundStyle(Obs.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .obsCard()
        } else {
            ForEach(tags.impacts) { impact in
                impactCard(impact)
            }
            Text("Evening tags align to the following night; daytime stress aligns to the same day. Compared against untagged observations within ±\(tags.baseline_window_days) days using Welch's t-test. High confidence requires n≥10 and baseline≥10, p<0.05, and |d|≥0.4; Medium requires n≥5 and baseline≥5, p<0.10, and |d|≥0.25.")
                .font(Obs.prose(12))
                .foregroundStyle(Obs.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
        }
    }

    private func impactCard(_ impact: TagImpact) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(impact.label)
                    .font(Obs.prose(17, .semibold))
                    .foregroundStyle(Obs.ink)
                Spacer()
                Text(impact.sufficient_data
                     ? "\(impact.tagged_days) tagged days"
                     : "\(impact.tagged_days)/\(impact.min_samples) nights needed")
                    .font(Obs.mono(13))
                    .foregroundStyle(Obs.muted)
            }
            let ready = impact.metrics.filter { $0.confidence != "insufficient" }
            if ready.isEmpty {
                Text("Needs at least \(impact.min_samples) paired nights (and \(impact.min_samples) untagged baseline nights within ±\(tags.baseline_window_days) days).")
                    .font(Obs.prose(13))
                    .foregroundStyle(Obs.muted)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(Array(ready.enumerated()), id: \.element.id) { idx, metric in
                    if idx > 0 { Rectangle().fill(Obs.rule).frame(height: 1) }
                    impactMetricRow(metric)
                }
            }
        }
        .obsCard()
    }

    private func impactMetricRow(_ metric: TagMetricImpact) -> some View {
        let dp = TagsFormat.decimals(forMetricKey: metric.key)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(metric.label)
                    .font(Obs.prose(15, .medium))
                    .foregroundStyle(Obs.ink)
                Text(metric.alignment == "same_day" ? "same day" : "next night")
                    .font(Obs.prose(11))
                    .foregroundStyle(Obs.muted)
                Spacer()
                Text(TagsFormat.signedDelta(metric.mean_delta, unit: metric.unit, decimals: dp))
                    .font(Obs.mono(15, .semibold))
                    .foregroundStyle(TagsFormat.directionColor(metric.direction))
                Text(TagsFormat.confidenceLabel(metric.confidence))
                    .font(Obs.mono(10, .semibold))
                    .foregroundStyle(TagsFormat.confidenceColor(metric.confidence))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .overlay(Capsule().stroke(TagsFormat.confidenceColor(metric.confidence).opacity(0.45), lineWidth: 1))
            }
            HStack(spacing: 12) {
                Text("n=\(metric.n) vs \(metric.baseline_n)")
                Text("med \(TagsFormat.signedDelta(metric.median_delta, unit: metric.unit, decimals: dp))")
                if let p = metric.p_value { Text(String(format: "p=%.3f", p)) }
                if let d = metric.cohens_d { Text(String(format: "d=%.2f", d)) }
            }
            .font(Obs.mono(11))
            .foregroundStyle(Obs.muted)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var experimentsContent: some View {
        Button { showNewExperiment = true } label: {
            ActionLabel(title: "Start N-of-1 experiment", icon: "plus", prominent: true)
        }
        .glassButton(prominent: true)

        if tags.experiments.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Rule("No experiments yet")
                Text("Create a 7–14 day protocol to compare Readiness, Sleep Score, HRV, Lowest HR, Deep %, and Daytime Stress against your prior baseline.")
                    .font(Obs.prose(14))
                    .foregroundStyle(Obs.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .obsCard()
        } else {
            ForEach(tags.experiments) { exp in
                experimentCard(exp)
            }
        }
    }

    private func experimentCard(_ exp: ExperimentSummary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(exp.name)
                    .font(Obs.prose(17, .semibold))
                    .foregroundStyle(Obs.ink)
                Text(Obs.sentence(exp.status))
                    .font(Obs.mono(11, .semibold))
                    .foregroundStyle(exp.status == "active" ? Obs.good : Obs.muted)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Obs.rule, in: Capsule())
                Spacer()
                Button(role: .destructive) {
                    deleteTarget = exp
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 13))
                        .foregroundStyle(Obs.muted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Delete \(exp.name)")
            }

            Text("\(exp.start_day) → \(exp.end_day) · \(exp.elapsed_days)/\(exp.total_days) days · \(exp.tagged_days_in_window) tagged · \(exp.baseline_days)d baseline")
                .font(Obs.mono(12))
                .foregroundStyle(Obs.muted)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Obs.rule)
                    Capsule().fill(Obs.good)
                        .frame(width: geo.size.width * TagsFormat.progressFraction(elapsed: exp.elapsed_days, total: exp.total_days))
                }
            }
            .frame(height: 4)

            if let note = exp.note, !note.isEmpty {
                Text(note)
                    .font(Obs.prose(13))
                    .foregroundStyle(Obs.ink2)
            }

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                ForEach(exp.metrics) { metric in
                    let dp = TagsFormat.decimals(forMetricKey: metric.key)
                    let valueText: String = metric.intervention_mean.map {
                        dp == 0 ? "\(Int($0.rounded())) \(metric.unit)" : String(format: "%.\(dp)f %@", $0, metric.unit)
                    } ?? "–"
                    let deltaText: String = metric.delta != nil
                        ? TagsFormat.signedDelta(metric.delta, unit: metric.unit, decimals: dp)
                        : "n=\(metric.intervention_n)"
                    VStack(alignment: .leading, spacing: 2) {
                        Text(metric.label)
                            .font(Obs.prose(11))
                            .foregroundStyle(Obs.muted)
                        Text(valueText)
                            .font(Obs.mono(15, .semibold))
                            .foregroundStyle(Obs.ink)
                        Text(deltaText)
                            .font(Obs.mono(11))
                            .foregroundStyle(TagsFormat.directionColor(metric.direction))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(9)
                    .background(Obs.rule.opacity(0.45), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .obsCard()
    }

    private func removeExperiment(_ exp: ExperimentSummary) {
        let dbPath = DB.url.path
        let expId = exp.id
        deleteTarget = nil
        actionError = nil
        Task {
            let result = await Task.detached {
                Result { try deleteExperiment(dbPath: dbPath, id: expId) }
            }.value
            switch result {
            case .success:
                reloadSummary()
            case .failure(let error):
                actionError = error.localizedDescription
            }
        }
    }
}

struct ExperimentEditorSheet: View {
    let catalog: [TagCatalogItem]
    let onSaved: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var selectedTag: String
    @State private var startDate = Date()
    @State private var endDate = Calendar.current.date(byAdding: .day, value: 13, to: Date()) ?? Date()
    @State private var baselineDays = 14
    @State private var note = ""
    @State private var saving = false
    @State private var errorMessage: String?

    private static let ymdFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    init(catalog: [TagCatalogItem], onSaved: @escaping () -> Void) {
        self.catalog = catalog
        self.onSaved = onSaved
        _selectedTag = State(initialValue: catalog.first?.slug ?? "magnesium")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Protocol") {
                    TextField("Name (e.g. Magnesium before bed)", text: $name)
                    Picker("Tag", selection: $selectedTag) {
                        ForEach(catalog) { item in
                            Text(item.label).tag(item.slug)
                        }
                    }
                    TextField("Optional note", text: $note, axis: .vertical)
                        .lineLimit(2...4)
                }
                Section("Window") {
                    DatePicker("Start day", selection: $startDate, displayedComponents: .date)
                    DatePicker("End day", selection: $endDate, in: startDate..., displayedComponents: .date)
                    Stepper("Baseline: \(baselineDays) days", value: $baselineDays, in: 7...60)
                }
                .onChange(of: startDate) { _, newStart in
                    if endDate < newStart { endDate = newStart }
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage).font(Obs.prose(13)).foregroundStyle(Obs.alert)
                    }
                }
            }
            .navigationTitle("New experiment")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "Saving…" : "Start") { submit() }
                        .disabled(saving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .tint(Obs.ink)
    }

    private func submit() {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }
        let startStr = Self.ymdFormatter.string(from: startDate)
        let endStr = Self.ymdFormatter.string(from: endDate)
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let optNote: String? = trimmedNote.isEmpty ? nil : trimmedNote
        let baseDays = UInt32(baselineDays)
        let tag = selectedTag
        let dbPath = DB.url.path
        saving = true
        errorMessage = nil
        Task {
            let result = await Task.detached {
                Result {
                    try createExperiment(
                        dbPath: dbPath,
                        name: trimmedName,
                        tag: tag,
                        startDay: startStr,
                        endDay: endStr,
                        baselineDays: baseDays,
                        note: optNote
                    )
                }
            }.value
            saving = false
            switch result {
            case .success:
                onSaved()
                dismiss()
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
    }
}
