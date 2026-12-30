import XCTest
import CoreLocation
import SQLite3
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

    private func tempDefaults() -> (UserDefaults, String) {
        let suite = "openoura-test-\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    func testIndoorRunIgnoresGPSAndSavesTypedDistance() throws {
        let (defaults, suite) = tempDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let path = tempDBPath("indoor")
        defer { try? FileManager.default.removeItem(atPath: path) }
        let store = WorkoutStore(pathProvider: { path }, ringDBPathProvider: { path })

        let recorder = RunRecorder(defaults: defaults)
        recorder.start(indoor: true)
        let now = Date()
        for i in 0..<10 {
            let ts = now.addingTimeInterval(Double(i))
            recorder.ingestLocation(CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: Double(i) * 0.00004, longitude: 0),
                altitude: 10, horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: ts), now: ts)
        }
        XCTAssertTrue(recorder.points.isEmpty)
        XCTAssertEqual(recorder.distanceMeters, 0)

        let distance = try RunRecorder.indoorDistanceMeters(from: "5,2", units: .metric)
        let saved = try recorder.finish(indoorDistanceMeters: distance, store: store)
        XCTAssertEqual(recorder.state, .idle)
        XCTAssertFalse(recorder.isIndoor)
        XCTAssertFalse(RunRecorder.hasIndoorRunInProgress(defaults: defaults))

        let loaded = try XCTUnwrap(store.list(sport: .run).first)
        XCTAssertTrue(loaded.indoor)
        XCTAssertEqual(loaded.label, "Indoor run")
        XCTAssertEqual(loaded.distanceMeters ?? 0, 5200, accuracy: 0.001)
        XCTAssertTrue(store.routePoints(workoutId: saved.id).isEmpty)
    }

    func testIndoorDistanceEntry() throws {
        XCTAssertNil(try RunRecorder.indoorDistanceMeters(from: "  ", units: .metric))
        XCTAssertEqual(try RunRecorder.indoorDistanceMeters(from: "3.1", units: .imperial) ?? 0,
                       3.1 * UnitSystem.metersPerMile, accuracy: 0.001)
        for bad in ["abc", "0", "-2", "1.2.3"] {
            XCTAssertThrowsError(try RunRecorder.indoorDistanceMeters(from: bad, units: .metric), bad)
        }
    }

    func testIndoorRunSurvivesAppBeingClosed() throws {
        let (defaults, suite) = tempDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = RunRecorder(defaults: defaults)
        first.start(indoor: true)
        Thread.sleep(forTimeInterval: 0.3)

        let relaunched = RunRecorder(defaults: defaults)
        relaunched.restoreIndoorRun()
        XCTAssertEqual(relaunched.state, .running)
        XCTAssertTrue(relaunched.isIndoor)
        XCTAssertGreaterThanOrEqual(relaunched.elapsedSeconds, 0.3)

        relaunched.pause()
        let paused = RunRecorder(defaults: defaults)
        paused.restoreIndoorRun()
        XCTAssertEqual(paused.state, .paused)
        XCTAssertEqual(paused.elapsedSeconds, relaunched.elapsedSeconds, accuracy: 0.001)

        paused.discard()
        XCTAssertFalse(RunRecorder.hasIndoorRunInProgress(defaults: defaults))

        // GPS runs are never picked up this way.
        let outdoor = RunRecorder(defaults: defaults)
        outdoor.start()
        XCTAssertFalse(RunRecorder.hasIndoorRunInProgress(defaults: defaults))
        outdoor.discard()
    }

    func testWorkoutsSavedBeforeIndoorRunsStayReadable() throws {
        let path = tempDBPath("pre-indoor")
        defer { try? FileManager.default.removeItem(atPath: path) }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TABLE personal_workouts (
                id TEXT PRIMARY KEY, sport TEXT NOT NULL, start_unix REAL NOT NULL,
                end_unix REAL NOT NULL, duration_s REAL NOT NULL, distance_m REAL,
                elevation_gain_m REAL, pool_length_m REAL, laps INTEGER, stroke TEXT,
                notes TEXT, created_unix REAL NOT NULL);
            INSERT INTO personal_workouts (id, sport, start_unix, end_unix, duration_s, created_unix)
                VALUES ('old-run', 'run', 1750000000, 1750001500, 1500, 1750001500);
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let store = WorkoutStore(pathProvider: { path }, ringDBPathProvider: { path })
        XCTAssertEqual(store.list().map(\.indoor), [false])

        var indoorRun = try XCTUnwrap(store.list().first)
        indoorRun.id = "indoor-run"
        indoorRun.startUnix += 86_400
        indoorRun.indoor = true
        try store.save(indoorRun)
        XCTAssertEqual(store.list().map(\.id), ["indoor-run", "old-run"])
        XCTAssertEqual(store.list().map(\.indoor), [true, false])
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

    func testActivityTimelineScrubReading() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 27, hour: 16, minute: 5))!

        // 96 × 15-min profile where bucket i has MET = i / 10.0.
        let profileToday = (0..<96).map { Double($0) / 10.0 }
        // Next day post-midnight profile (bucket 0..3 -> 00:07.5 .. 00:52.5).
        let profileNext = (0..<96).map { 10.0 + Double($0) }

        // Past day (2026-12-26, nowHour == nil): full waking day has recorded MET values.
        var pastSummary = Summary(nights: [
            NightRow(ymd: "2026-12-25", start: "23:00", end: "07:00", wake_ymd: "2026-12-26", in_bed_h: 8),
        ])
        pastSummary.activity_profile = ["2026-12-26": profileToday, "2026-12-27": profileNext]

        let pastTimeline = pastSummary.wakingActivityTimeline(for: "2026-12-26", now: now, calendar: cal)
        XCTAssertNil(pastTimeline.nowHour)
        // startHour = 7.0, endHour = 23.0, span = 16.0h
        let start = pastTimeline.reading(atFraction: 0.0)
        XCTAssertEqual(start.clock, "07:00")
        XCTAssertEqual(start.met ?? -1, 2.8, accuracy: 1e-9) // bucket 28 covers 07:00-07:15 (midpoint 07:07.5)

        let mid = pastTimeline.reading(atFraction: 0.5)
        XCTAssertEqual(mid.clock, "15:00")
        XCTAssertEqual(mid.met ?? -1, 6.0, accuracy: 1e-9) // bucket 60 covers 15:00-15:15

        // Exact minute resolution: 7.0 + (2.53 / 16) * 16 = 9.53 ≈ 09:32
        let exact = pastTimeline.reading(atFraction: 2.53 / 16.0)
        XCTAssertEqual(exact.clock, "09:32")
        XCTAssertEqual(exact.met ?? -1, 3.8, accuracy: 1e-9) // bucket 38 (09:30-09:45, midpoint 09:37.5)

        let end = pastTimeline.reading(atFraction: 1.0)
        XCTAssertEqual(end.clock, "23:00")
        XCTAssertEqual(end.met ?? -1, 9.2, accuracy: 1e-9) // bucket 92 (23:00-23:15, midpoint 23:07.5)

        // Clamping out-of-range and non-finite fractions.
        XCTAssertEqual(pastTimeline.reading(atFraction: -0.25), start)
        XCTAssertEqual(pastTimeline.reading(atFraction: 1.25), end)
        XCTAssertEqual(pastTimeline.reading(atFraction: .nan), start)

        // Today (2026-12-27, nowHour == 16:05): before now has MET; past now returns clock only (nil MET).
        var todaySummary = Summary(nights: [
            NightRow(ymd: "2026-12-26", start: "23:00", end: "07:00", wake_ymd: "2026-12-27", in_bed_h: 8),
        ])
        todaySummary.activity_profile = ["2026-12-27": profileToday, "2026-12-28": profileNext]
        let todayTimeline = todaySummary.wakingActivityTimeline(for: "2026-12-27", now: now, calendar: cal)
        let beforeNow = todayTimeline.reading(atFraction: 0.5)
        XCTAssertEqual(beforeNow.clock, "15:00")
        XCTAssertEqual(beforeNow.met ?? -1, 6.0, accuracy: 1e-9)
        let afterNow = todayTimeline.reading(atFraction: 1.0)
        XCTAssertEqual(afterNow.clock, "23:00")
        XCTAssertNil(afterNow.met)

        // Post-midnight wrap-around WITH next-day profile (now is 2026-12-27 16:05, so nowHour == nil).
        let lateWithNext = Summary(nights: [
            NightRow(ymd: "2026-12-25", start: "01:00", end: "08:00", wake_ymd: "2026-12-25", in_bed_h: 7),
        ])
        var lateWithNextSummary = lateWithNext
        lateWithNextSummary.activity_profile = ["2026-12-26": profileToday, "2026-12-27": profileNext]
        let lateTimelineWithNext = lateWithNextSummary.wakingActivityTimeline(for: "2026-12-26", now: now, calendar: cal)
        XCTAssertEqual(lateTimelineWithNext.endHour, 25.0, accuracy: 1e-9)
        let afterMidnight = lateTimelineWithNext.reading(atFraction: (24.5 - lateTimelineWithNext.startHour) / (lateTimelineWithNext.endHour - lateTimelineWithNext.startHour))
        XCTAssertEqual(afterMidnight.clock, "00:30")
        XCTAssertNotNil(afterMidnight.met)
        XCTAssertEqual(afterMidnight.met ?? -1, 12.0, accuracy: 1e-9) // next-day bucket 2 (00:30-00:45)

        // Post-midnight wrap-around WITHOUT next-day profile leaves MET nil past midnight.
        var lateWithoutNextSummary = lateWithNext
        lateWithoutNextSummary.activity_profile = ["2026-12-26": profileToday]
        let lateTimelineWithoutNext = lateWithoutNextSummary.wakingActivityTimeline(for: "2026-12-26", now: now, calendar: cal)
        let afterMidnightMissing = lateTimelineWithoutNext.reading(atFraction: 1.0)
        XCTAssertEqual(afterMidnightMissing.clock, "01:00")
        XCTAssertNil(afterMidnightMissing.met)

        // Empty points still resolve exact clock time with nil MET.
        let emptyTimeline = WakingActivityTimeline(
            startHour: 7.0,
            endHour: 23.0,
            nowHour: nil,
            points: [],
            startCaption: "wake 07:00",
            endCaption: "bed 23:00"
        )
        let emptyMid = emptyTimeline.reading(atFraction: 0.5)
        XCTAssertEqual(emptyMid.clock, "15:00")
        XCTAssertNil(emptyMid.met)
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

    func testActivitiesDecodeAndAnswersReachTheSharedStore() throws {
        let json = """
        {"activity":[{"source":"open_activity","start_unix":1798392600,"end_unix":1798396380,"start":"2026-12-27 17:30",
          "end":"18:33","duration_min":63,"label":"strength training","status":"detected","label_confidence":0.98,
          "learned":false,"avg_hr":127.0,"max_hr":null,"avg_met":6.9,"active_kcal":465.0,"is_workout":1.0,
          "top3":[["strength training",0.98]]}],
         "activity_dismissed":[],"activity_names":["padel","walking"]}
        """
        let summary = try JSONDecoder().decode(Summary.self, from: Data(json.utf8))
        let session = try XCTUnwrap(summary.activity.first)
        XCTAssertEqual([session.day, session.startHM, session.title], ["2026-12-27", "17:30", "Strength training"])
        XCTAssertFalse(session.isConfirmed)
        XCTAssertEqual(summary.activity_names, ["padel", "walking"])

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("openoura-labels-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = dir.appendingPathComponent("oura.db").path
        let stored = { try String(contentsOf: dir.appendingPathComponent("activity_labels.json"), encoding: .utf8) }
        try ActivityLabels.save("Padel", from: session.startDate, to: session.endDate, replacing: session, dbPath: db)
        XCTAssertTrue(try stored().contains("padel"))
        try ActivityLabels.reset(start: session.start_unix, end: session.end_unix, dbPath: db)
        XCTAssertFalse(try stored().contains("padel"))
        XCTAssertThrowsError(try ActivityLabels.save("  ", from: session.startDate, to: session.endDate, dbPath: db))
    }
}
