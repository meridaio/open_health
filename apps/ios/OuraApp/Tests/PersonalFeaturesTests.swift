import XCTest
import CoreLocation
@testable import OuraApp

final class PersonalFeaturesTests: XCTestCase {
    private func tempDBPath(_ name: String) -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("openoura-test-\(name)-\(UUID().uuidString).db")
            .path
    }

    func testWorkoutStoreSaveListFilterAndGPX() throws {
        let path = tempDBPath("workouts")
        defer { try? FileManager.default.removeItem(atPath: path) }
        let store = WorkoutStore(pathProvider: { path }, ringDBPathProvider: { path })

        let run = PersonalWorkout(
            id: "run-1",
            sport: .run,
            startUnix: 1_750_000_000,
            endUnix: 1_750_001_500,
            durationSeconds: 1500,
            distanceMeters: 5000,
            elevationGainMeters: 42,
            poolLengthMeters: nil,
            laps: nil,
            stroke: nil,
            notes: "Easy 5k",
            createdUnix: 1_750_001_505
        )
        let pts = [
            RoutePoint(seq: 0, tsUnix: 1_750_000_000, lat: 37.7749, lon: -122.4194, altMeters: 10, speedMps: 3.3, horizontalAccuracyMeters: 5),
            RoutePoint(seq: 1, tsUnix: 1_750_000_010, lat: 37.7752, lon: -122.4190, altMeters: 12, speedMps: 3.4, horizontalAccuracyMeters: 5),
        ]
        try store.save(run, points: pts)

        let swim = PersonalWorkout(
            id: "swim-1",
            sport: .swim,
            startUnix: 1_750_010_000,
            endUnix: 1_750_011_800,
            durationSeconds: 1800,
            distanceMeters: 1500,
            elevationGainMeters: nil,
            poolLengthMeters: 25.0,
            laps: 60,
            stroke: "Freestyle",
            notes: nil,
            createdUnix: 1_750_011_805
        )
        try store.save(swim)

        let all = store.list()
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(all.first?.id, "swim-1")

        let onlyRuns = store.list(sport: .run)
        XCTAssertEqual(onlyRuns.count, 1)
        XCTAssertEqual(onlyRuns.first?.formattedDistance(units: .metric), "5.00 km")
        XCTAssertEqual(onlyRuns.first?.formattedPace(units: .metric), "5:00 /km")
        XCTAssertEqual(onlyRuns.first?.formattedDistance(units: .imperial), "3.11 mi")
        XCTAssertEqual(onlyRuns.first?.formattedPace(units: .imperial), "8:02 /mi")

        let onlySwims = store.list(sport: .swim)
        XCTAssertEqual(onlySwims.count, 1)
        XCTAssertEqual(onlySwims.first?.formattedDistance(units: .metric), "1500 m")
        XCTAssertEqual(onlySwims.first?.formattedPace(units: .metric), "2:00 /100m")
        // A 25 m pool stays in meters even when the app is set to imperial.
        XCTAssertEqual(onlySwims.first?.formattedDistance(units: .imperial), "1500 m")
        XCTAssertEqual(onlySwims.first?.formattedPace(units: .imperial), "2:00 /100m")

        let loadedPts = store.routePoints(workoutId: "run-1")
        XCTAssertEqual(loadedPts.count, 2)
        XCTAssertEqual(loadedPts[0].lat, 37.7749, accuracy: 1e-6)

        // Verify VACUUM INTO backup + PRAGMA quick_check + atomic replace.
        let backupPath = tempDBPath("workouts-backup")
        defer { try? FileManager.default.removeItem(atPath: backupPath) }
        try store.backup(to: backupPath)
        let verdict = try WorkoutStore.integrityCheck(path: backupPath)
        XCTAssertEqual(verdict.lowercased(), "ok")

        let gpx = WorkoutStore.makeGPX(workout: run, points: loadedPts)
        XCTAssertTrue(gpx.contains("<gpx version=\"1.1\""))
        XCTAssertTrue(gpx.contains("lat=\"37.7749000\""))

        try store.delete(id: "run-1")
        XCTAssertEqual(store.list().count, 1)
        XCTAssertTrue(store.routePoints(workoutId: "run-1").isEmpty)

        // Atomically restore from the backup made before deletion -> both workouts return.
        try store.replaceDatabase(withVerifiedStaging: URL(fileURLWithPath: backupPath))
        XCTAssertEqual(store.list().count, 2)
        XCTAssertEqual(store.routePoints(workoutId: "run-1").count, 2)
    }

    func testAtomicReplacePreservesLiveDBWhenStagingMissing() throws {
        let livePath = tempDBPath("atomic-live")
        defer { try? FileManager.default.removeItem(atPath: livePath) }
        let store = WorkoutStore(pathProvider: { livePath }, ringDBPathProvider: { livePath })
        let swim = PersonalWorkout(
            id: "keep-me",
            sport: .swim,
            startUnix: 1_750_010_000,
            endUnix: 1_750_011_800,
            durationSeconds: 1800,
            distanceMeters: 1000,
            elevationGainMeters: nil,
            poolLengthMeters: 25.0,
            laps: 40,
            stroke: "Freestyle",
            notes: nil,
            createdUnix: 1_750_011_805
        )
        try store.save(swim)

        let missing = URL(fileURLWithPath: tempDBPath("does-not-exist"))
        XCTAssertThrowsError(try AtomicSQLiteFile.replace(liveURL: URL(fileURLWithPath: livePath), withVerifiedStaging: missing))
        // Original database must remain intact after failed replace.
        XCTAssertEqual(store.list().map(\.id), ["keep-me"])
    }

    func testRunRecorderFailedFinishPausesCleanlyWithoutDoubleCounting() throws {
        let recorder = RunRecorder()
        recorder.start()
        Thread.sleep(forTimeInterval: 1.1)

        // Create a file where a directory is expected so store.save() fails.
        let blocker = tempDBPath("blocker-file")
        FileManager.default.createFile(atPath: blocker, contents: Data("x".utf8))
        defer { try? FileManager.default.removeItem(atPath: blocker) }
        let badStore = WorkoutStore(pathProvider: { blocker + "/impossible.db" }, ringDBPathProvider: { blocker })

        XCTAssertThrowsError(try recorder.finish(notes: "retry test", store: badStore))
        // After a failed save, recorder must be honestly paused, NOT running.
        XCTAssertEqual(recorder.state, .paused)
        let frozenAfterFailure = recorder.elapsedSeconds
        XCTAssertGreaterThan(frozenAfterFailure, 1.0)

        Thread.sleep(forTimeInterval: 0.3)
        // Elapsed time must not advance while paused, and retry must not double-count.
        XCTAssertEqual(recorder.elapsedSeconds, frozenAfterFailure, accuracy: 0.001)

        let goodPath = tempDBPath("good-retry")
        defer { try? FileManager.default.removeItem(atPath: goodPath) }
        let goodStore = WorkoutStore(pathProvider: { goodPath }, ringDBPathProvider: { goodPath })
        let saved = try recorder.finish(notes: "retry test", store: goodStore)
        XCTAssertEqual(recorder.state, .idle)
        XCTAssertEqual(saved.durationSeconds, frozenAfterFailure, accuracy: 0.01)
        XCTAssertEqual(goodStore.list().count, 1)
    }

    func testGzipCodecRoundTripAndRFC1952Header() throws {
        let original = Data(String(repeating: "Open Oura SQLite snapshot payload 0123456789\n", count: 500).utf8)
        let gz = try GzipCodec.compress(original)
        XCTAssertGreaterThan(gz.count, 18)
        XCTAssertLessThan(gz.count, original.count)
        // RFC 1952 gzip magic header: 0x1f 0x8b 0x08
        XCTAssertEqual(gz[0], 0x1f)
        XCTAssertEqual(gz[1], 0x8b)
        XCTAssertEqual(gz[2], 0x08)

        let restored = try GzipCodec.decompress(gz)
        XCTAssertEqual(restored, original)
    }

    func testKeyBundleEncryptDecryptAndWrongPassphrase() throws {
        let payload = RingKeyPayload(
            ring_auth_key: "0123456789abcdef0123456789abcdef",
            ring_serial: "GEN4-ABC123"
        )
        let bundle = try KeyBundleCrypto.encrypt(payload: payload, passphrase: "correct-horse-battery")
        XCTAssertEqual(bundle.version, 1)
        XCTAssertEqual(bundle.kdf, "pbkdf2-hmac-sha256")

        let decoded = try KeyBundleCrypto.decrypt(bundle: bundle, passphrase: "correct-horse-battery")
        XCTAssertEqual(decoded, payload)

        XCTAssertThrowsError(try KeyBundleCrypto.decrypt(bundle: bundle, passphrase: "wrong-passphrase"))
    }

    func testPairingURIParser() {
        let token = String(repeating: "a", count: 64)
        let pin = String(repeating: "b", count: 64)
        let uri = "ourabackup://v1?url=https%3A%2F%2Foura-backup.home.arpa%3A8443&token=\(token)&pin=\(pin)"
        let cfg = BackupServerConfig.parse(pairingURI: uri)
        XCTAssertNotNil(cfg)
        XCTAssertEqual(cfg?.serverURL, "https://oura-backup.home.arpa:8443")
        XCTAssertEqual(cfg?.token, token)
        XCTAssertEqual(cfg?.tlsPinSHA256, pin)
        XCTAssertEqual(cfg?.isConfigured, true)

        // Local-CA trusted server omits `pin` so iOS uses standard OS trust store.
        let caUri = "ourabackup://v1?url=https%3A%2F%2Foura-backup.home.arpa%3A8443&token=\(token)"
        let caCfg = BackupServerConfig.parse(pairingURI: caUri)
        XCTAssertNotNil(caCfg)
        XCTAssertEqual(caCfg?.tlsPinSHA256, "")
        XCTAssertEqual(caCfg?.isConfigured, true)

        // Duplicate query keys or double-pasted URI must NEVER trap.
        let dupKeys = "ourabackup://v1?url=https%3A%2F%2Fold.local%3A8443&url=https%3A%2F%2Foura-backup.home.arpa%3A8443&token=\(token)"
        let dupCfg = BackupServerConfig.parse(pairingURI: dupKeys)
        XCTAssertEqual(dupCfg?.serverURL, "https://oura-backup.home.arpa:8443")

        let pastedTwice = uri + uri
        XCTAssertNil(BackupServerConfig.parse(pairingURI: pastedTwice))
    }

    func testRunRecorderLivePaceUnbiasedAtAnyCadence() {
        // Test exact 4:00 /km (4.1667 m/s) pace at both 1 Hz and sparse 5 s GPS cadences.
        let speedMps = 1000.0 / 240.0 // 240 s/km = 4:00 /km
        for stepSec in [1.0, 5.0] {
            let recorder = RunRecorder()
            recorder.start()
            let t0 = Date(timeIntervalSince1970: 1_750_000_000)
            // Move due north: 1 degree latitude ≈ 111,132.95 m near equator (use CLLocation.distance for exact expected pace).
            let latPerMeter = 1.0 / 111_132.95
            let steps = Int(40.0 / stepSec)
            var prevLoc: CLLocation?
            var totalDist = 0.0
            for i in 0...steps {
                let dt = Double(i) * stepSec
                let ts = t0.addingTimeInterval(dt)
                let lat = dt * speedMps * latPerMeter
                let loc = CLLocation(
                    coordinate: CLLocationCoordinate2D(latitude: lat, longitude: 0.0),
                    altitude: 10,
                    horizontalAccuracy: 5,
                    verticalAccuracy: 5,
                    timestamp: ts
                )
                if let prev = prevLoc { totalDist += loc.distance(from: prev) }
                prevLoc = loc
                recorder.ingestLocation(loc, now: ts)
            }
            let truePaceSecPerKm = 40.0 / (totalDist / 1000.0)
            let reported = recorder.currentPaceSecPerKm
            XCTAssertNotNil(reported, "expected live pace for stepSec=\(stepSec)")
            XCTAssertEqual(reported ?? 0, truePaceSecPerKm, accuracy: 0.5, "pace biased at stepSec=\(stepSec)")
            recorder.discard()
        }
    }

    func testRunRecorderSplitsFollowLatchedUnitAndClampLength() {
        // ~2.1 km due north at 4 m/s, 1 Hz fixes.
        func run(splitMeters: Double) -> (splits: Int, distance: Double) {
            let recorder = RunRecorder()
            recorder.start(splitMeters: splitMeters)
            let t0 = Date(timeIntervalSince1970: 1_750_000_000)
            let latPerMeter = 1.0 / 111_132.95
            for i in 0...525 {
                let ts = t0.addingTimeInterval(Double(i))
                let loc = CLLocation(
                    coordinate: CLLocationCoordinate2D(latitude: Double(i) * 4.0 * latPerMeter, longitude: 0.0),
                    altitude: 10, horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: ts)
                recorder.ingestLocation(loc, now: ts)
            }
            defer { recorder.discard() }
            return (recorder.splits.count, recorder.distanceMeters)
        }

        let km = run(splitMeters: 1000)
        XCTAssertGreaterThan(km.distance, 2000)
        XCTAssertEqual(km.splits, Int(km.distance / 1000))

        let mi = run(splitMeters: UnitSystem.metersPerMile)
        XCTAssertEqual(mi.splits, Int(mi.distance / UnitSystem.metersPerMile))

        // A non-positive length must not hang the split loop: it's clamped to 1 m.
        let clamped = run(splitMeters: 0)
        XCTAssertEqual(clamped.splits, Int(clamped.distance))
    }

    func testActivityNowMarkerPositions() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int) -> Date {
            cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
        }

        XCTAssertNil(Summary.dayNowFraction(for: "2026-12-26", now: date(2026, 12, 27, 16, 5), calendar: cal))
        XCTAssertNil(Summary.dayNowFraction(for: "2026-12-28", now: date(2026, 12, 27, 16, 5), calendar: cal))
        XCTAssertEqual(Summary.dayNowFraction(for: "2026-12-27", now: date(2026, 12, 27, 0, 0), calendar: cal) ?? -1, 0.0, accuracy: 1e-9)
        XCTAssertEqual(Summary.dayNowFraction(for: "2026-12-27", now: date(2026, 12, 27, 12, 0), calendar: cal) ?? -1, 0.5, accuracy: 1e-9)
        XCTAssertEqual(Summary.dayNowFraction(for: "2026-12-27", now: date(2026, 12, 27, 16, 5), calendar: cal) ?? -1, (16 * 60 + 5) / 1440.0, accuracy: 1e-9)

        let summary = Summary(nights: [
            NightRow(ymd: "2026-12-26", start: "23:00", end: "07:00", wake_ymd: "2026-12-27", in_bed_h: 8),
        ])
        let midDay = summary.wakingActivityTimeline(for: "2026-12-27", now: date(2026, 12, 27, 16, 5), calendar: cal)
        XCTAssertEqual(midDay.nowHour ?? -1, 16.0 + 5.0 / 60.0, accuracy: 1e-9)

        let pastBed = summary.wakingActivityTimeline(for: "2026-12-27", now: date(2026, 12, 27, 23, 30), calendar: cal)
        XCTAssertEqual(pastBed.nowHour ?? -1, 23.5, accuracy: 1e-9)
        XCTAssertEqual(pastBed.endHour, 23.5, accuracy: 1e-9)

        let beforeWake = summary.wakingActivityTimeline(for: "2026-12-27", now: date(2026, 12, 27, 5, 30), calendar: cal)
        XCTAssertNil(beforeWake.nowHour)

        let pastDay = summary.wakingActivityTimeline(for: "2026-12-26", now: date(2026, 12, 27, 16, 5), calendar: cal)
        XCTAssertNil(pastDay.nowHour)

        let lateOwl = Summary(nights: [
            NightRow(ymd: "2026-12-25", start: "01:00", end: "08:00", wake_ymd: "2026-12-25", in_bed_h: 7),
        ])
        let openAfterMidnight = lateOwl.wakingActivityTimeline(for: "2026-12-26", now: date(2026, 12, 27, 0, 30), calendar: cal)
        XCTAssertEqual(openAfterMidnight.nowHour ?? -1, 24.5, accuracy: 1e-9)
        XCTAssertEqual(openAfterMidnight.endHour, 25.0, accuracy: 1e-9)

        let afterMidnightPastEnd = lateOwl.wakingActivityTimeline(for: "2026-12-26", now: date(2026, 12, 27, 9, 0), calendar: cal)
        XCTAssertNil(afterMidnightPastEnd.nowHour)
        XCTAssertEqual(afterMidnightPastEnd.endHour, 25.0, accuracy: 1e-9)

        let closedAfterMidnight = Summary(nights: [
            NightRow(ymd: "2026-12-26", start: "01:00", end: "08:00", wake_ymd: "2026-12-26", in_bed_h: 7),
            NightRow(ymd: "2026-12-25", start: "01:00", end: "08:00", wake_ymd: "2026-12-25", in_bed_h: 7),
        ])
        XCTAssertNil(closedAfterMidnight.wakingActivityTimeline(for: "2026-12-26", now: date(2026, 12, 27, 0, 30), calendar: cal).nowHour)
    }

    @MainActor
    func testNowClockDelayAndRefresh() {
        let base = Date(timeIntervalSinceReferenceDate: 600_000_000) // exact minute boundary
        XCTAssertEqual(NowClock.nextMinuteDelay(from: base), 60.05, accuracy: 1e-6)
        XCTAssertEqual(NowClock.nextMinuteDelay(from: base.addingTimeInterval(30)), 30.05, accuracy: 1e-6)
        XCTAssertEqual(NowClock.nextMinuteDelay(from: base.addingTimeInterval(59.99)), 0.06, accuracy: 1e-6)
        XCTAssertEqual(NowClock.nextMinuteDelay(from: base.addingTimeInterval(0.05)), 60.00, accuracy: 1e-6)

        let clock = NowClock(observeSystem: false)
        let target = base.addingTimeInterval(1234)
        clock.refresh(at: target, schedule: false)
        XCTAssertEqual(clock.now, target)
    }
}
