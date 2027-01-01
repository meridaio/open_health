import Foundation
import WidgetKit

extension WidgetSnapshot {
    /// Build a compact widget snapshot from the shared core's `Summary` payload.
    /// Keeps skin temperature in °C and stores `unitSystemRaw` so widgets format
    /// consistently with the app's current metric/imperial setting.
    init(
        summary: Summary,
        units: UnitSystem = .current,
        updatedAt: Date = Date(),
        lastSyncAt: Date? = nil
    ) {
        let day = summary.days.first ?? ""
        let night = day.isEmpty ? nil : summary.night(forDay: day)
        let latestReadiness = summary.readiness.last
        let activity = day.isEmpty ? nil : summary.activity_daily[day]

        let hypnogram: [Int]
        if let blocks = night?.stages_5min, !blocks.isEmpty {
            hypnogram = Self.downsampleHypnogram(blocks, maxBuckets: 96)
        } else if let raw = night?.hypnogram, !raw.isEmpty {
            let fiveMin = Self.foldToFiveMin(raw)
            hypnogram = Self.downsampleHypnogram(fiveMin, maxBuckets: 96)
        } else {
            hypnogram = []
        }

        let hrv = summary.vitals.hrv.latest ?? night?.hrv_ms
        let rhr = summary.vitals.rhr.latest ?? night?.rhr
        let skinTemp = night?.skin_temp ?? summary.nightlySeries(\.skin_temp).last?.value
        let spo2 = night?.spo2_mean ?? summary.nightlySeries(\.spo2_mean).last?.value

        self.init(
            updatedAt: updatedAt,
            day: day,
            grade: latestReadiness?.grade,
            score: latestReadiness?.score.map { Int($0.rounded()) },
            digest: summary.digest,
            sleepGrade: night?.sleep_score?.grade,
            sleepScore: night?.sleep_score.map { Int($0.score.rounded()) },
            inBedHours: night?.in_bed_h,
            sleepStart: night?.start,
            sleepEnd: night?.end,
            hypnogram: hypnogram,
            hrvMs: hrv,
            rhrBpm: rhr,
            skinTempC: skinTemp,
            spo2Pct: spo2,
            steps: activity?.steps.map { Int($0.rounded()) },
            activeKcal: activity?.active_kcal.map { Int($0.rounded()) },
            batteryPct: summary.device?.battery_pct,
            lastSyncAt: lastSyncAt,
            unitSystemRaw: units.rawValue
        )
    }
}

enum WidgetSync {
    /// Persist a fresh `WidgetSnapshot` and ask WidgetKit to reload timelines.
    /// Skips `WidgetCenter` reloads during XCTest runs.
    static func refresh(
        summary: Summary,
        lastSyncAt: Date? = nil,
        units: UnitSystem = .current,
        updatedAt: Date = Date()
    ) {
        guard summary.error == nil else { return }
        let resolvedSync = lastSyncAt ?? WidgetSnapshotStore.load()?.lastSyncAt
        let snapshot = WidgetSnapshot(
            summary: summary,
            units: units,
            updatedAt: updatedAt,
            lastSyncAt: resolvedSync
        )
        WidgetSnapshotStore.save(snapshot)
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        WidgetCenter.shared.reloadAllTimelines()
    }
}
