import XCTest
@testable import OuraApp

final class GlanceabilityTests: XCTestCase {
    private func makeUTCDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let comps = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)
        return cal.date(from: comps)!
    }

    private func makeCalendar() -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return cal
    }

    // MARK: - WidgetSnapshot

    func testWidgetSnapshotFromSummaryAndRoundTrip() throws {
        let json = """
        {
          "digest": "Steady recovery overnight.",
          "device": { "battery_pct": 18 },
          "vitals": {
            "hrv": { "latest": 62.4, "series": [58, 62.4] },
            "rhr": { "latest": 51.2, "series": [53, 51.2] }
          },
          "readiness": [
            { "date": "2026-12-30", "score": 88.4, "grade": "A", "stats": [] }
          ],
          "nights": [
            {
              "ymd": "2026-12-29",
              "wake_ymd": "2026-12-30",
              "start": "23:15",
              "end": "06:45",
              "in_bed_h": 7.5,
              "skin_temp": 36.0,
              "spo2_mean": 97.6,
              "stages_5min": [4, 2, 1, 1, 2, 3, 3, 2, 0, 4],
              "sleep_score": { "score": 86.2, "grade": "A", "components": [] }
            }
          ],
          "activity_profile": { "2026-12-30": [0.1, 0.2] },
          "activity_daily": { "2026-12-30": { "steps": 8123.6, "active_kcal": 455.2 } }
        }
        """
        let summary = try JSONDecoder().decode(Summary.self, from: Data(json.utf8))
        let fixedNow = makeUTCDate(2026, 12, 30, 8, 0)
        let snapshot = WidgetSnapshot(
            summary: summary,
            units: .imperial,
            updatedAt: fixedNow,
            lastSyncAt: fixedNow
        )

        XCTAssertEqual(snapshot.day, "2026-12-30")
        XCTAssertEqual(snapshot.grade, "A")
        XCTAssertEqual(snapshot.score, 88)
        XCTAssertEqual(snapshot.digest, "Steady recovery overnight.")
        XCTAssertEqual(snapshot.sleepGrade, "A")
        XCTAssertEqual(snapshot.sleepScore, 86)
        XCTAssertEqual(snapshot.inBedHours ?? 0, 7.5, accuracy: 0.001)
        XCTAssertEqual(snapshot.sleepStart, "23:15")
        XCTAssertEqual(snapshot.sleepEnd, "06:45")
        XCTAssertEqual(snapshot.hypnogram, [4, 2, 1, 1, 2, 3, 3, 2, 0, 4])
        XCTAssertEqual(snapshot.hrvMs ?? 0, 62.4, accuracy: 0.001)
        XCTAssertEqual(snapshot.rhrBpm ?? 0, 51.2, accuracy: 0.001)
        XCTAssertEqual(snapshot.skinTempC ?? 0, 36.0, accuracy: 0.001)
        XCTAssertEqual(snapshot.formattedSkinTemp, "96.8°F")
        XCTAssertEqual(snapshot.formattedSpO2, "98%")
        XCTAssertEqual(snapshot.steps, 8124)
        XCTAssertEqual(snapshot.activeKcal, 455)
        XCTAssertEqual(snapshot.batteryPct, 18)
        XCTAssertTrue(snapshot.isBatteryLow)
        XCTAssertFalse(snapshot.isBatteryCritical)

        // JSON round-trip with ISO8601 dates
        let encoded = try WidgetSnapshotStore.makeEncoder().encode(snapshot)
        let decoded = try WidgetSnapshotStore.makeDecoder().decode(WidgetSnapshot.self, from: encoded)
        XCTAssertEqual(decoded, snapshot)
    }

    func testWidgetSnapshotStoreFileAndDefaultsFallback() throws {
        let suite = "openoura-widget-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("widget-snap-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let snap = WidgetSnapshot(
            updatedAt: makeUTCDate(2026, 12, 30, 9, 0),
            day: "2026-12-30",
            grade: "S",
            score: 96,
            batteryPct: 82,
            unitSystemRaw: "metric"
        )
        XCTAssertTrue(WidgetSnapshotStore.save(snap, defaults: defaults, fileURL: tempURL))
        let loaded = WidgetSnapshotStore.load(defaults: defaults, fileURL: tempURL)
        XCTAssertEqual(loaded, snap)
        XCTAssertEqual(loaded?.formattedSkinTemp, "–")

        // Corrupt file gracefully falls back to defaults / nil.
        try Data("not-json".utf8).write(to: tempURL)
        XCTAssertNil(WidgetSnapshotStore.load(defaults: defaults, fileURL: tempURL))

        // App Group save with unprovisioned group ID falls back to UserDefaults.
        let unprovisionedGroup = "group.invalid.test.\(UUID().uuidString)"
        XCTAssertTrue(WidgetSnapshotStore.save(snap, appGroup: unprovisionedGroup, defaults: defaults))
        XCTAssertEqual(WidgetSnapshotStore.load(appGroup: unprovisionedGroup, defaults: defaults), snap)
    }

    func testHypnogramFoldingAndDownsampling() {
        let raw30s = Array(repeating: 1, count: 10) + Array(repeating: 2, count: 10) + Array(repeating: 0, count: 10)
        XCTAssertEqual(WidgetSnapshot.foldToFiveMin(raw30s), [1, 2, 0])

        let longNight = Array(repeating: 1, count: 60) + Array(repeating: 3, count: 60)
        let downsampled = WidgetSnapshot.downsampleHypnogram(longNight, maxBuckets: 20)
        XCTAssertEqual(downsampled.count, 20)
        XCTAssertEqual(Array(downsampled.prefix(10)), Array(repeating: 1, count: 10))
        XCTAssertEqual(Array(downsampled.suffix(10)), Array(repeating: 3, count: 10))
    }

    private func makeNight(start: String, inBedHours: Double) throws -> NightRow {
        let json = """
        { "start": "\(start)", "in_bed_h": \(inBedHours) }
        """
        return try JSONDecoder().decode(NightRow.self, from: Data(json.utf8))
    }

    private func makeDevice(batteryPct: Int) throws -> Device {
        let json = """
        { "battery_pct": \(batteryPct) }
        """
        return try JSONDecoder().decode(Device.self, from: Data(json.utf8))
    }

    // MARK: - NotificationPlanner

    func testTypicalBedtimeDerivesMedianAcrossMidnightAndSkipsNaps() throws {
        let n1 = try makeNight(start: "23:30", inBedHours: 7.5)
        let n2 = try makeNight(start: "00:30", inBedHours: 7.0)
        let n3 = try makeNight(start: "23:00", inBedHours: 8.0)
        let nap = try makeNight(start: "14:00", inBedHours: 1.0)
        let nights = [nap, n1, n2, n3]

        let typical = NotificationPlanner.typicalBedtimeMinutes(from: nights)
        XCTAssertEqual(typical, 23 * 60 + 30)
        XCTAssertNil(NotificationPlanner.typicalBedtimeMinutes(from: [nap]))
    }

    func testLowBatteryAlertSchedulingFallbackThresholdCancellationAndDedup() throws {
        let cal = makeCalendar()
        let morning = makeUTCDate(2026, 12, 30, 10, 0)

        var prefs = NotificationPreferences()
        prefs.lowBatteryEnabled = true
        prefs.lowBatteryThreshold = 20

        // No nights -> falls back to 21:00; battery == threshold (20%) triggers alert.
        var summary = Summary()
        summary.device = try makeDevice(batteryPct: 20)
        let actions = NotificationPlanner.plan(
            summary: summary,
            preferences: prefs,
            state: NotificationScheduleState(),
            now: morning,
            calendar: cal
        )
        XCTAssertTrue(actions.contains(.scheduleLowBattery(
            fireDate: makeUTCDate(2026, 12, 30, 21, 0),
            batteryPct: 20,
            threshold: 20
        )))

        // With typical bedtime 23:30 -> fires 90 minutes prior at 22:00.
        summary.nights = [try makeNight(start: "23:30", inBedHours: 7.5)]
        let actionsWithBedtime = NotificationPlanner.plan(
            summary: summary,
            preferences: prefs,
            state: NotificationScheduleState(),
            now: morning,
            calendar: cal
        )
        XCTAssertTrue(actionsWithBedtime.contains(.scheduleLowBattery(
            fireDate: makeUTCDate(2026, 12, 30, 22, 0),
            batteryPct: 20,
            threshold: 20
        )))

        // Already notified today -> suppressed.
        let deduped = NotificationPlanner.plan(
            summary: summary,
            preferences: prefs,
            state: NotificationScheduleState(lastLowBatteryNotifiedDay: "2026-12-30"),
            now: morning,
            calendar: cal
        )
        XCTAssertFalse(deduped.contains { action in
            if case .scheduleLowBattery = action { return true }
            return false
        })

        // Battery charged above threshold -> cancels pending alert and clears dedup.
        summary.device = try makeDevice(batteryPct: 21)
        let charged = NotificationPlanner.plan(
            summary: summary,
            preferences: prefs,
            state: NotificationScheduleState(lastLowBatteryNotifiedDay: "2026-12-30"),
            now: morning,
            calendar: cal
        )
        XCTAssertTrue(charged.contains(.cancelLowBattery(clearDedup: true)))

        // Inside pre-bedtime window (22:15 for 23:30 bedtime) -> delivers in 60s.
        summary.device = try makeDevice(batteryPct: 15)
        let insideWindowNow = makeUTCDate(2026, 12, 30, 22, 15)
        let inWindow = NotificationPlanner.plan(
            summary: summary,
            preferences: prefs,
            state: NotificationScheduleState(),
            now: insideWindowNow,
            calendar: cal
        )
        XCTAssertTrue(inWindow.contains(.scheduleLowBattery(
            fireDate: insideWindowNow.addingTimeInterval(60),
            batteryPct: 15,
            threshold: 20
        )))
    }

    func testWindDownAndSymptomRadarGating() throws {
        let cal = makeCalendar()
        let now = makeUTCDate(2026, 12, 30, 8, 30)

        let night = try makeNight(start: "00:15", inBedHours: 7.0)
        var summary = Summary(nights: [night])
        summary.symptoms = IllnessResult(
            available: true,
            status: "MINOR_SIGNS",
            trafficLight: "MINOR_SIGNS",
            score: 1.0,
            decision: 1,
            date: "2026-12-30",
            daysWithData: 30,
            biomarkers: []
        )

        var prefs = NotificationPreferences()
        prefs.windDownEnabled = true
        prefs.windDownOffsetMinutes = 60
        prefs.symptomAlertEnabled = true

        // 00:15 minus 60 min wraps cleanly across midnight to 23:15.
        let actions = NotificationPlanner.plan(
            summary: summary,
            preferences: prefs,
            state: NotificationScheduleState(),
            now: now,
            calendar: cal
        )
        XCTAssertTrue(actions.contains(.scheduleWindDown(hour: 23, minute: 15)))
        XCTAssertTrue(actions.contains(.fireSymptomAlert(trafficLight: "MINOR_SIGNS", day: "2026-12-30")))

        // Custom wind-down overrides typical bedtime.
        prefs.windDownUseCustomTime = true
        prefs.windDownCustomMinutes = 21 * 60 + 45
        let customActions = NotificationPlanner.plan(
            summary: summary,
            preferences: prefs,
            state: NotificationScheduleState(lastSymptomNotifiedDay: "2026-12-30"),
            now: now,
            calendar: cal
        )
        XCTAssertTrue(customActions.contains(.scheduleWindDown(hour: 21, minute: 45)))
        XCTAssertFalse(customActions.contains { action in
            if case .fireSymptomAlert = action { return true }
            return false
        })

        // Stale Symptom Radar from a previous day must not re-alert today.
        summary.symptoms?.date = "2026-12-29"
        let staleSigns = NotificationPlanner.plan(
            summary: summary,
            preferences: prefs,
            state: NotificationScheduleState(),
            now: now,
            calendar: cal
        )
        XCTAssertFalse(staleSigns.contains { action in
            if case .fireSymptomAlert = action { return true }
            return false
        })

        // NO_SIGNS never triggers Symptom Radar alert.
        summary.symptoms?.date = "2026-12-30"
        summary.symptoms?.trafficLight = "NO_SIGNS"
        summary.symptoms?.status = "NO_SIGNS"
        let noSigns = NotificationPlanner.plan(
            summary: summary,
            preferences: prefs,
            state: NotificationScheduleState(),
            now: now,
            calendar: cal
        )
        XCTAssertFalse(noSigns.contains { action in
            if case .fireSymptomAlert = action { return true }
            return false
        })
    }

    // MARK: - RunActivityAttributes & Live Activity Throttling

    func testRunActivityContentStateFormattingAndRoundTrip() throws {
        let measuredAt = makeUTCDate(2026, 12, 30, 7, 25)
        let state = RunActivityAttributes.ContentState(
            elapsedSec: 1500,
            distanceMeters: 5000,
            currentPaceSecPerKm: 300,
            avgPaceSecPerKm: 300,
            splitCount: 5,
            isPaused: false,
            measuredAt: measuredAt
        )
        XCTAssertEqual(state.timerAnchorDate, makeUTCDate(2026, 12, 30, 7, 0))
        XCTAssertEqual(state.formattedElapsed, "25:00")
        XCTAssertEqual(state.formattedDistanceWithUnit(isImperial: false), "5.00 km")
        XCTAssertEqual(state.formattedDistanceWithUnit(isImperial: true), "3.11 mi")
        XCTAssertEqual(state.formattedCompactDistance(isImperial: false), "5.0 km")
        XCTAssertEqual(state.formattedPaceWithUnit(state.currentPaceSecPerKm, isImperial: false), "5:00 /km")
        XCTAssertEqual(state.formattedPaceWithUnit(state.currentPaceSecPerKm, isImperial: true), "8:02 /mi")

        var paused = state
        paused.elapsedSec = 3725
        paused.currentPaceSecPerKm = nil
        paused.isPaused = true
        XCTAssertEqual(paused.formattedElapsed, "1:02:05")
        XCTAssertEqual(paused.formattedPace(paused.currentPaceSecPerKm, isImperial: false), "–:––")

        let decoded = try JSONDecoder().decode(
            RunActivityAttributes.ContentState.self,
            from: JSONEncoder().encode(paused)
        )
        XCTAssertEqual(decoded, paused)
    }

    func testRunLiveActivityThrottling() {
        let t0 = makeUTCDate(2026, 12, 30, 7, 0)
        // First update always fires.
        XCTAssertTrue(RunLiveActivityController.shouldUpdate(
            lastUpdate: nil, now: t0, lastSplitCount: 0, newSplitCount: 0, lastPaused: false, newPaused: false
        ))
        // Within 3s with no state transition -> throttled.
        XCTAssertFalse(RunLiveActivityController.shouldUpdate(
            lastUpdate: t0, now: t0.addingTimeInterval(1.5), lastSplitCount: 0, newSplitCount: 0, lastPaused: false, newPaused: false
        ))
        // At 3s -> allowed.
        XCTAssertTrue(RunLiveActivityController.shouldUpdate(
            lastUpdate: t0, now: t0.addingTimeInterval(3.0), lastSplitCount: 0, newSplitCount: 0, lastPaused: false, newPaused: false
        ))
        // Pause transition or new split bypasses throttle immediately.
        XCTAssertTrue(RunLiveActivityController.shouldUpdate(
            lastUpdate: t0, now: t0.addingTimeInterval(0.5), lastSplitCount: 0, newSplitCount: 0, lastPaused: false, newPaused: true
        ))
        XCTAssertTrue(RunLiveActivityController.shouldUpdate(
            lastUpdate: t0, now: t0.addingTimeInterval(0.5), lastSplitCount: 0, newSplitCount: 1, lastPaused: false, newPaused: false
        ))
    }
}
