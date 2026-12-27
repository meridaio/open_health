import XCTest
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
        XCTAssertEqual(onlyRuns.first?.formattedDistance(metric: true), "5.00 km")
        XCTAssertEqual(onlyRuns.first?.formattedPace(metric: true), "5:00 /km")

        let onlySwims = store.list(sport: .swim)
        XCTAssertEqual(onlySwims.count, 1)
        XCTAssertEqual(onlySwims.first?.formattedDistance(), "1500 m")
        XCTAssertEqual(onlySwims.first?.formattedPace(), "2:00 /100m")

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
    }
}
