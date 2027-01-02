import SwiftUI
import WidgetKit

struct TracenTimelineEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot?
}

struct TracenTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> TracenTimelineEntry {
        TracenTimelineEntry(date: Date(), snapshot: .placeholder)
    }

    func getSnapshot(in context: Context, completion: @escaping (TracenTimelineEntry) -> Void) {
        let loaded = WidgetSnapshotStore.load()
        let snapshot = loaded ?? (context.isPreview ? .placeholder : nil)
        completion(TracenTimelineEntry(date: Date(), snapshot: snapshot))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<TracenTimelineEntry>) -> Void) {
        let now = Date()
        let snapshot = WidgetSnapshotStore.load()
        let entry = TracenTimelineEntry(date: now, snapshot: snapshot)
        // App pushes updates via WidgetCenter.shared.reloadAllTimelines(); periodic refresh
        // acts as a gentle fallback across midnight transitions.
        let nextRefresh = Calendar.current.date(byAdding: .minute, value: 30, to: now)
            ?? now.addingTimeInterval(1800)
        completion(Timeline(entries: [entry], policy: .after(nextRefresh)))
    }
}

// MARK: - 1. Readiness & Vitals (Home Small/Medium + Lock Screen Rectangular/Inline)

struct ReadinessVitalsWidget: Widget {
    static let kind = "TracenReadinessVitals"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: TracenTimelineProvider()) { entry in
            ReadinessVitalsEntryView(snapshot: entry.snapshot)
        }
        .configurationDisplayName("Readiness & Vitals")
        .description("Your daily letter grade, HRV, resting HR, skin temp, and ring battery.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular, .accessoryInline])
    }
}

private struct ReadinessVitalsEntryView: View {
    let snapshot: WidgetSnapshot?
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        switch family {
        case .systemSmall:
            smallView
                .containerBackground(for: .widget) {
                    TracenPalette.skyGradient(for: colorScheme)
                }
        case .systemMedium:
            mediumView
                .containerBackground(for: .widget) {
                    TracenPalette.skyGradient(for: colorScheme)
                }
        case .accessoryRectangular:
            rectangularView
                .containerBackground(.clear, for: .widget)
        case .accessoryInline:
            inlineView
                .containerBackground(.clear, for: .widget)
        default:
            smallView
                .containerBackground(for: .widget) {
                    TracenPalette.skyGradient(for: colorScheme)
                }
        }
    }

    @ViewBuilder private var smallView: some View {
        if let s = snapshot {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center) {
                    Text("Readiness")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(TracenPalette.muted(colorScheme))
                    Spacer(minLength: 4)
                    WidgetBatteryBadge(batteryPct: s.batteryPct)
                }

                Spacer(minLength: 0)

                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(s.grade ?? "–")
                        .font(.system(size: 56, weight: .bold))
                        .foregroundStyle(TracenPalette.grade(s.grade, colorScheme))
                        .widgetAccentable()
                    Text(s.formattedScore)
                        .font(TracenPalette.mono(26, .semibold))
                        .foregroundStyle(TracenPalette.ink(colorScheme))
                }
                .lineLimit(1)
                .minimumScaleFactor(0.75)

                Spacer(minLength: 0)

                HStack(spacing: 10) {
                    compactVital("HRV", s.formattedHRV)
                    compactVital("RHR", s.formattedRHR)
                }
            }
            .padding(2)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Readiness")
            .accessibilityValue(readinessSpokenValue(s))
        } else {
            emptyState("Readiness", message: "Open Tracen to sync")
        }
    }

    @ViewBuilder private var mediumView: some View {
        if let s = snapshot {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center) {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(s.grade ?? "–")
                            .font(.system(size: 54, weight: .bold))
                            .foregroundStyle(TracenPalette.grade(s.grade, colorScheme))
                            .widgetAccentable()
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(s.formattedScore)
                                    .font(TracenPalette.mono(26, .semibold))
                                    .foregroundStyle(TracenPalette.ink(colorScheme))
                                Text("Readiness")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(TracenPalette.muted(colorScheme))
                            }
                            if let digest = s.digest, !digest.isEmpty {
                                Text(digest)
                                    .font(.system(size: 11))
                                    .foregroundStyle(TracenPalette.ink2(colorScheme))
                                    .lineLimit(2)
                            }
                        }
                    }
                    Spacer(minLength: 8)
                    VStack(alignment: .trailing, spacing: 6) {
                        WidgetBatteryBadge(batteryPct: s.batteryPct)
                        if let steps = s.steps {
                            Text("\(steps.formatted()) steps")
                                .font(TracenPalette.mono(10))
                                .foregroundStyle(TracenPalette.muted(colorScheme))
                        }
                    }
                }

                Spacer(minLength: 0)

                HStack(spacing: 8) {
                    vitalPill("HRV", s.formattedHRV, unit: "ms", accent: TracenPalette.hrv(colorScheme))
                    vitalPill("RHR", s.formattedRHR, unit: "bpm", accent: TracenPalette.heart(colorScheme))
                    vitalPill("Temp", s.formattedSkinTempValue, unit: s.temperatureUnit, accent: TracenPalette.temperature(colorScheme))
                }
            }
            .padding(2)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Readiness and vitals")
            .accessibilityValue(readinessSpokenValue(s))
        } else {
            emptyState("Readiness", message: "Open Tracen to sync your ring")
        }
    }

    @ViewBuilder private var rectangularView: some View {
        if let s = snapshot {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(s.grade ?? "–")
                        .font(.system(size: 18, weight: .bold))
                        .widgetAccentable()
                    Text(s.formattedScore)
                        .font(TracenPalette.mono(16, .semibold))
                    Spacer(minLength: 4)
                    Label(s.formattedBattery, systemImage: TracenPalette.batterySymbol(for: s.batteryPct))
                        .font(TracenPalette.mono(11, .medium))
                        .labelStyle(.titleAndIcon)
                }
                Text("HRV \(s.formattedHRV) ms · RHR \(s.formattedRHR) bpm")
                    .font(TracenPalette.mono(11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                if let sleep = s.inBedHours, sleep > 0 {
                    Text("Sleep \(s.formattedInBed) · \(s.formattedSkinTemp)")
                        .font(TracenPalette.mono(11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Readiness")
            .accessibilityValue(readinessSpokenValue(s))
        } else {
            VStack(alignment: .leading, spacing: 2) {
                Text("Tracen")
                    .font(.headline)
                Text("Open app to sync")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var inlineView: some View {
        if let s = snapshot {
            let gradePart = s.grade ?? "–"
            let scorePart = s.score.map(String.init) ?? "–"
            let batteryPart = s.batteryPct.map { " · \($0)%" } ?? ""
            Label("\(gradePart) \(scorePart)\(batteryPart)", systemImage: TracenPalette.batterySymbol(for: s.batteryPct))
                .accessibilityLabel("Readiness \(gradePart) \(scorePart), battery \(s.formattedBattery)")
        } else {
            Text("Tracen · sync")
        }
    }

    private func compactVital(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(TracenPalette.muted(colorScheme))
            Text(value)
                .font(TracenPalette.mono(13, .semibold))
                .foregroundStyle(TracenPalette.ink(colorScheme))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func vitalPill(_ label: String, _ value: String, unit: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Circle()
                    .fill(accent)
                    .frame(width: 5, height: 5)
                Text(label)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(TracenPalette.muted(colorScheme))
            }
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value)
                    .font(TracenPalette.mono(14, .semibold))
                    .foregroundStyle(TracenPalette.ink(colorScheme))
                Text(unit)
                    .font(.system(size: 10))
                    .foregroundStyle(TracenPalette.muted(colorScheme))
            }
            .lineLimit(1)
            .minimumScaleFactor(0.75)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TracenPalette.panel(colorScheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func emptyState(_ title: String, message: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(TracenPalette.ink(colorScheme))
            Spacer()
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(TracenPalette.muted(colorScheme))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private func readinessSpokenValue(_ s: WidgetSnapshot) -> String {
        var parts: [String] = []
        if let grade = s.grade { parts.append("Grade \(grade)") }
        if let score = s.score { parts.append("\(score)") }
        if let hrv = s.hrvMs { parts.append("HRV \(Int(hrv.rounded())) milliseconds") }
        if let rhr = s.rhrBpm { parts.append("resting heart rate \(Int(rhr.rounded())) beats per minute") }
        if let pct = s.batteryPct { parts.append("ring battery \(pct) percent") }
        return parts.isEmpty ? "No data yet" : parts.joined(separator: ", ")
    }
}

// MARK: - 2. Last Night Sleep (Home Medium)

struct LastNightSleepWidget: Widget {
    static let kind = "TracenLastNightSleep"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: TracenTimelineProvider()) { entry in
            LastNightSleepEntryView(snapshot: entry.snapshot)
        }
        .configurationDisplayName("Last Night")
        .description("Sleep grade, time in bed, window, and compact hypnogram.")
        .supportedFamilies([.systemMedium])
    }
}

private struct LastNightSleepEntryView: View {
    let snapshot: WidgetSnapshot?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            if let s = snapshot {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(s.sleepGrade ?? "–")
                                .font(.system(size: 32, weight: .bold))
                                .foregroundStyle(TracenPalette.grade(s.sleepGrade, colorScheme))
                                .widgetAccentable()
                            VStack(alignment: .leading, spacing: 1) {
                                Text("Last night")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(TracenPalette.ink(colorScheme))
                                if let score = s.sleepScore {
                                    Text("Score \(score)")
                                        .font(TracenPalette.mono(11))
                                        .foregroundStyle(TracenPalette.muted(colorScheme))
                                }
                            }
                        }
                        Spacer(minLength: 8)
                        Text(s.formattedInBed)
                            .font(TracenPalette.mono(20, .semibold))
                            .foregroundStyle(TracenPalette.ink(colorScheme))
                    }

                    if s.hypnogram.count > 1 {
                        WidgetHypnoCanvas(stages: s.hypnogram)
                            .frame(height: 52)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .background(
                                TracenPalette.panel(colorScheme),
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                            )
                    } else {
                        Text("No sleep staging recorded for this night.")
                            .font(.system(size: 12))
                            .foregroundStyle(TracenPalette.muted(colorScheme))
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    }

                    HStack {
                        Text(s.sleepStart ?? "–")
                        Spacer()
                        Text(s.sleepEnd ?? "–")
                    }
                    .font(TracenPalette.mono(11))
                    .foregroundStyle(TracenPalette.muted(colorScheme))
                }
                .padding(2)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Last night sleep")
                .accessibilityValue(spokenSleepValue(s))
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Last night")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(TracenPalette.ink(colorScheme))
                    Spacer()
                    Text("Open Tracen to sync your sleep data.")
                        .font(.system(size: 12))
                        .foregroundStyle(TracenPalette.muted(colorScheme))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
        .containerBackground(for: .widget) {
            TracenPalette.skyGradient(for: colorScheme)
        }
    }

    private func spokenSleepValue(_ s: WidgetSnapshot) -> String {
        var parts: [String] = []
        if let g = s.sleepGrade { parts.append("Grade \(g)") }
        if let sc = s.sleepScore { parts.append("score \(sc)") }
        if let h = s.inBedHours { parts.append(String(format: "%.1f hours in bed", h)) }
        if let start = s.sleepStart, let end = s.sleepEnd { parts.append("from \(start) to \(end)") }
        return parts.isEmpty ? "No sleep data yet" : parts.joined(separator: ", ")
    }
}

// MARK: - 3. Lock Screen Circular Readiness Gauge

struct ReadinessLockScreenWidget: Widget {
    static let kind = "TracenReadinessGauge"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: TracenTimelineProvider()) { entry in
            ReadinessCircularView(snapshot: entry.snapshot)
                .containerBackground(.clear, for: .widget)
        }
        .configurationDisplayName("Readiness Gauge")
        .description("Letter grade and readiness score gauge on your Lock Screen.")
        .supportedFamilies([.accessoryCircular])
    }
}

private struct ReadinessCircularView: View {
    let snapshot: WidgetSnapshot?

    var body: some View {
        let progress = Double(max(0, min(100, snapshot?.score ?? 0))) / 100.0
        ZStack {
            AccessoryWidgetBackground()
            Circle()
                .stroke(.secondary.opacity(0.3), lineWidth: 4)
                .padding(3)
            Circle()
                .trim(from: 0, to: progress)
                .stroke(style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .padding(3)
                .widgetAccentable()
            VStack(spacing: -2) {
                Text(snapshot?.grade ?? "–")
                    .font(.system(size: 18, weight: .bold))
                    .widgetAccentable()
                Text(snapshot?.formattedScore ?? "–")
                    .font(TracenPalette.mono(10, .medium))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Readiness")
        .accessibilityValue(
            snapshot.map { "Grade \($0.grade ?? "none"), score \($0.formattedScore)" } ?? "No data"
        )
    }
}

// MARK: - 4. Lock Screen Circular Ring Battery Gauge

struct BatteryLockScreenWidget: Widget {
    static let kind = "TracenRingBattery"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: TracenTimelineProvider()) { entry in
            BatteryCircularView(snapshot: entry.snapshot)
                .containerBackground(.clear, for: .widget)
        }
        .configurationDisplayName("Ring Battery")
        .description("Your Oura ring battery level on your Lock Screen.")
        .supportedFamilies([.accessoryCircular])
    }
}

private struct BatteryCircularView: View {
    let snapshot: WidgetSnapshot?

    var body: some View {
        let pct = snapshot?.batteryPct
        let progress = Double(max(0, min(100, pct ?? 0))) / 100.0
        ZStack {
            AccessoryWidgetBackground()
            Circle()
                .stroke(.secondary.opacity(0.3), lineWidth: 4)
                .padding(3)
            if pct != nil {
                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .padding(3)
                    .widgetAccentable()
            }
            VStack(spacing: 1) {
                Image(systemName: TracenPalette.batterySymbol(for: pct))
                    .font(.system(size: 10, weight: .semibold))
                Text(snapshot?.formattedBattery ?? "–")
                    .font(TracenPalette.mono(11, .semibold))
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Ring battery")
        .accessibilityValue(pct.map { "\($0) percent" } ?? "unavailable")
    }
}
