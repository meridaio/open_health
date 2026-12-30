import Foundation
import SQLite3

private let SQLITE_TRANSIENT_DESTRUCTOR = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Safely replaces a live SQLite database (plus its WAL/SHM sidecars) using a verified
/// staging file placed in the SAME directory, guaranteeing an atomic same-volume swap
/// and rolling back sidecars if replacement fails.
enum AtomicSQLiteFile {
    static func replace(liveURL: URL, withVerifiedStaging stagedTempURL: URL) throws {
        let fm = FileManager.default
        let dir = liveURL.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        // Stage inside the target directory so rename/replace is guaranteed same-filesystem.
        let nonce = UUID().uuidString
        let sameDirStaging = dir.appendingPathComponent(".\(liveURL.lastPathComponent).stage-\(nonce)")
        try? fm.removeItem(at: sameDirStaging)
        try fm.copyItem(at: stagedTempURL, to: sameDirStaging)
        defer { try? fm.removeItem(at: sameDirStaging) }

        // Park any existing WAL/SHM sidecars so they cannot replay onto the restored DB,
        // while keeping them recoverable if replacing the main DB file fails.
        let sidecarSuffixes = ["-wal", "-shm"]
        var parkedSidecars: [(original: URL, backup: URL)] = []
        for suffix in sidecarSuffixes {
            let orig = URL(fileURLWithPath: liveURL.path + suffix)
            if fm.fileExists(atPath: orig.path) {
                let bak = dir.appendingPathComponent(".\(liveURL.lastPathComponent)\(suffix).bak-\(nonce)")
                try? fm.removeItem(at: bak)
                try fm.moveItem(at: orig, to: bak)
                parkedSidecars.append((orig, bak))
            }
        }

        do {
            if fm.fileExists(atPath: liveURL.path) {
                _ = try fm.replaceItemAt(
                    liveURL,
                    withItemAt: sameDirStaging,
                    backupItemName: nil,
                    options: .usingNewMetadataOnly
                )
            } else {
                try fm.moveItem(at: sameDirStaging, to: liveURL)
            }
            for item in parkedSidecars {
                try? fm.removeItem(at: item.backup)
            }
        } catch {
            // Roll back parked WAL/SHM sidecars so the live database stays intact.
            for item in parkedSidecars {
                if !fm.fileExists(atPath: item.original.path), fm.fileExists(atPath: item.backup.path) {
                    try? fm.moveItem(at: item.backup, to: item.original)
                }
            }
            throw error
        }
    }
}

enum WorkoutSport: String, Codable, CaseIterable, Identifiable {
    case run
    case swim

    var id: String { rawValue }
    var label: String { self == .run ? "Run" : "Swim" }
    var symbol: String { self == .run ? "figure.run" : "figure.pool.swim" }
}

struct PersonalWorkout: Identifiable, Codable, Hashable {
    var id: String
    var sport: WorkoutSport
    var startUnix: Double
    var endUnix: Double
    var durationSeconds: Double
    var distanceMeters: Double?
    var elevationGainMeters: Double?
    var poolLengthMeters: Double?
    var laps: Int?
    var stroke: String?
    var notes: String?
    var createdUnix: Double
    /// A treadmill run: no GPS route, and any distance was typed in by hand.
    var indoor: Bool = false

    var label: String { indoor && sport == .run ? "Indoor run" : sport.label }

    var startDate: Date { Date(timeIntervalSince1970: startUnix) }
    var endDate: Date { Date(timeIntervalSince1970: endUnix) }

    var dayYMD: String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: startDate)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    var startHM: String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: startDate)
    }

    var formattedDuration: String {
        let total = max(0, Int(durationSeconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }

    /// Pool swims keep the pool's own unit (a 25 yd pool is counted in yards whatever
    /// the setting); runs and open-water swims follow the app-wide unit system.
    private func swimInYards(_ units: UnitSystem) -> Bool {
        if let pool = poolLengthMeters { return abs(pool - 22.86) < 0.05 }
        return !units.isMetric
    }

    func formattedDistance(units: UnitSystem = .current) -> String? {
        guard let d = distanceMeters, d > 0 else { return nil }
        switch sport {
        case .run:
            return String(format: "%.2f %@", units.distance(d), units.distanceUnit)
        case .swim:
            if swimInYards(units) {
                return "\(Int((d / UnitSystem.metersPerYard).rounded())) yd"
            }
            return "\(Int(d.rounded())) m"
        }
    }

    func formattedPace(units: UnitSystem = .current) -> String? {
        guard let d = distanceMeters, d > 10, durationSeconds > 1 else { return nil }
        switch sport {
        case .run:
            let secPerUnit = durationSeconds / units.distance(d)
            let m = Int(secPerUnit) / 60
            let s = Int(secPerUnit) % 60
            return String(format: "%d:%02d /%@", m, s, units.distanceUnit)
        case .swim:
            let isYards = swimInYards(units)
            let unitMeters = isYards ? 100 * UnitSystem.metersPerYard : 100.0
            let secPer100 = durationSeconds / (d / unitMeters)
            let m = Int(secPer100) / 60
            let s = Int(secPer100) % 60
            return String(format: "%d:%02d /100%@", m, s, isYards ? "yd" : "m")
        }
    }
}

struct RoutePoint: Codable, Equatable, Identifiable {
    var seq: Int
    var tsUnix: Double
    var lat: Double
    var lon: Double
    var altMeters: Double?
    var speedMps: Double?
    var horizontalAccuracyMeters: Double?

    var id: Int { seq }
}

/// Decoded output from Rust `workoutRingMetricsJson(dbPath:startUnix:endUnix:)`.
struct RingWorkoutMetrics: Codable, Equatable {
    var start_unix: Double?
    var end_unix: Double?
    var hr_avg: Double?
    var hr_min: Double?
    var hr_max: Double?
    var hr_count: Int?
    var hr_samples: [[Double]]?
    var met_avg: Double?
    var met_max: Double?
    var met_samples: [[Double]]?
    var active_kcal: Double?
    var temp_avg_c: Double?
    var coverage_pct: Double?
    var error: String?

    var hasAnySignal: Bool {
        (hr_count ?? 0) > 0 || !(met_samples ?? []).isEmpty || temp_avg_c != nil
    }

    var hrSeries: [Double] {
        (hr_samples ?? []).compactMap { $0.count >= 2 ? $0[1] : nil }
    }
}

/// Stores user-recorded runs, GPS routes, and ring-only swims in their own dedicated
/// `workouts.db` inside Application Support. Keeping workouts separate from `oura.db`
/// ensures:
///   • "Reset local sync data" never wipes runs or swims (which the ring never held)
///   • "Export data" exports synced ring events only — never leaking home GPS routes
///   • `BackupManager` backs up and restores `workouts.db` independently and atomically.
final class WorkoutStore {
    static let shared = WorkoutStore()
    static let didChangeNotification = Notification.Name("openoura.workouts.didChange")

    static var defaultURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("workouts.db")
    }

    private let pathProvider: () -> String
    private let ringDBPathProvider: () -> String
    private let lock = NSLock()

    init(pathProvider: @escaping () -> String = { WorkoutStore.defaultURL.path },
         ringDBPathProvider: @escaping () -> String = { DB.readPath() }) {
        self.pathProvider = pathProvider
        self.ringDBPathProvider = ringDBPathProvider
    }

    var databaseURL: URL {
        URL(fileURLWithPath: pathProvider())
    }

    enum StoreError: LocalizedError {
        case open(String)
        case exec(String)
        case prepare(String)

        var errorDescription: String? {
            switch self {
            case .open(let m): return "Could not open workout database: \(m)"
            case .exec(let m): return "Workout database error: \(m)"
            case .prepare(let m): return "Workout query failed: \(m)"
            }
        }
    }

    private func openWritable() throws -> OpaquePointer {
        let path = pathProvider()
        let dir = URL(fileURLWithPath: path).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close(db)
            throw StoreError.open(msg)
        }
        sqlite3_busy_timeout(db, 5000)
        try ensureSchema(db)
        return db
    }

    private func ensureSchema(_ db: OpaquePointer) throws {
        let sql = """
        PRAGMA journal_mode = WAL;
        PRAGMA foreign_keys = ON;
        CREATE TABLE IF NOT EXISTS personal_workouts (
            id TEXT PRIMARY KEY,
            sport TEXT NOT NULL,
            start_unix REAL NOT NULL,
            end_unix REAL NOT NULL,
            duration_s REAL NOT NULL,
            distance_m REAL,
            elevation_gain_m REAL,
            pool_length_m REAL,
            laps INTEGER,
            stroke TEXT,
            notes TEXT,
            created_unix REAL NOT NULL,
            indoor INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX IF NOT EXISTS idx_personal_workouts_start
            ON personal_workouts (start_unix DESC);
        CREATE TABLE IF NOT EXISTS personal_workout_points (
            workout_id TEXT NOT NULL,
            seq INTEGER NOT NULL,
            ts_unix REAL NOT NULL,
            lat REAL NOT NULL,
            lon REAL NOT NULL,
            alt_m REAL,
            speed_mps REAL,
            horizontal_accuracy_m REAL,
            PRIMARY KEY (workout_id, seq),
            FOREIGN KEY (workout_id) REFERENCES personal_workouts(id) ON DELETE CASCADE
        );
        """
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "schema error"
            sqlite3_free(errMsg)
            throw StoreError.exec(msg)
        }
        if !hasIndoorColumn(db),
           sqlite3_exec(db, "ALTER TABLE personal_workouts ADD COLUMN indoor INTEGER NOT NULL DEFAULT 0;",
                        nil, nil, nil) != SQLITE_OK {
            throw StoreError.exec(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Databases (and backups) written before indoor runs existed lack this column until
    /// the next write migrates them.
    private func hasIndoorColumn(_ db: OpaquePointer) -> Bool {
        var stmt: OpaquePointer?
        let sql = "SELECT 1 FROM pragma_table_info('personal_workouts') WHERE name = 'indoor';"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    /// Write a clean, single-file consistent copy of `workouts.db` via `VACUUM INTO`.
    func backup(to destPath: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let src = pathProvider()
        guard FileManager.default.fileExists(atPath: src) else {
            throw StoreError.open("no workouts database yet")
        }
        try? FileManager.default.removeItem(atPath: destPath)
        var db: OpaquePointer?
        guard sqlite3_open_v2(src, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let db else {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close(db)
            throw StoreError.open(msg)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 5000)

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "VACUUM INTO ?1;", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw StoreError.prepare(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, destPath)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw StoreError.exec(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Run `PRAGMA quick_check` on a candidate workouts DB file before restoring it.
    static func integrityCheck(path: String) throws -> String {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close(db)
            throw StoreError.open(msg)
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA quick_check;", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw StoreError.prepare(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0) else {
            throw StoreError.exec("quick_check returned no result")
        }
        return String(cString: ptr)
    }

    /// Atomically replace `workouts.db` with a verified staging file under the store lock.
    func replaceDatabase(withVerifiedStaging stagingURL: URL) throws {
        lock.lock()
        defer { lock.unlock() }
        try AtomicSQLiteFile.replace(liveURL: databaseURL, withVerifiedStaging: stagingURL)
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
    }

    func save(_ workout: PersonalWorkout, points: [RoutePoint] = []) throws {
        lock.lock()
        defer { lock.unlock() }
        let db = try openWritable()
        defer { sqlite3_close(db) }

        guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
            throw StoreError.exec(String(cString: sqlite3_errmsg(db)))
        }
        do {
            let sql = """
            INSERT OR REPLACE INTO personal_workouts
                (id, sport, start_unix, end_unix, duration_s, distance_m, elevation_gain_m,
                 pool_length_m, laps, stroke, notes, created_unix, indoor)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13);
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                throw StoreError.prepare(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }

            bindText(stmt, 1, workout.id)
            bindText(stmt, 2, workout.sport.rawValue)
            sqlite3_bind_double(stmt, 3, workout.startUnix)
            sqlite3_bind_double(stmt, 4, workout.endUnix)
            sqlite3_bind_double(stmt, 5, workout.durationSeconds)
            bindOptionalDouble(stmt, 6, workout.distanceMeters)
            bindOptionalDouble(stmt, 7, workout.elevationGainMeters)
            bindOptionalDouble(stmt, 8, workout.poolLengthMeters)
            bindOptionalInt(stmt, 9, workout.laps)
            bindOptionalText(stmt, 10, workout.stroke)
            bindOptionalText(stmt, 11, workout.notes)
            sqlite3_bind_double(stmt, 12, workout.createdUnix)
            sqlite3_bind_int(stmt, 13, workout.indoor ? 1 : 0)

            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw StoreError.exec(String(cString: sqlite3_errmsg(db)))
            }

            var delStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM personal_workout_points WHERE workout_id = ?1;", -1, &delStmt, nil) == SQLITE_OK,
               let delStmt {
                bindText(delStmt, 1, workout.id)
                _ = sqlite3_step(delStmt)
                sqlite3_finalize(delStmt)
            }

            if !points.isEmpty {
                let ptSql = """
                INSERT INTO personal_workout_points
                    (workout_id, seq, ts_unix, lat, lon, alt_m, speed_mps, horizontal_accuracy_m)
                VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8);
                """
                var ptStmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, ptSql, -1, &ptStmt, nil) == SQLITE_OK, let ptStmt else {
                    throw StoreError.prepare(String(cString: sqlite3_errmsg(db)))
                }
                defer { sqlite3_finalize(ptStmt) }

                for (idx, pt) in points.enumerated() {
                    sqlite3_reset(ptStmt)
                    sqlite3_clear_bindings(ptStmt)
                    bindText(ptStmt, 1, workout.id)
                    sqlite3_bind_int(ptStmt, 2, Int32(idx))
                    sqlite3_bind_double(ptStmt, 3, pt.tsUnix)
                    sqlite3_bind_double(ptStmt, 4, pt.lat)
                    sqlite3_bind_double(ptStmt, 5, pt.lon)
                    bindOptionalDouble(ptStmt, 6, pt.altMeters)
                    bindOptionalDouble(ptStmt, 7, pt.speedMps)
                    bindOptionalDouble(ptStmt, 8, pt.horizontalAccuracyMeters)
                    guard sqlite3_step(ptStmt) == SQLITE_DONE else {
                        throw StoreError.exec(String(cString: sqlite3_errmsg(db)))
                    }
                }
            }

            guard sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK else {
                throw StoreError.exec(String(cString: sqlite3_errmsg(db)))
            }
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            throw error
        }

        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
    }

    func list(sport: WorkoutSport? = nil, limit: Int = 200) -> [PersonalWorkout] {
        lock.lock()
        defer { lock.unlock() }
        let path = pathProvider()
        guard FileManager.default.fileExists(atPath: path) else { return [] }
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            return []
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 5000)

        // This connection is read-only, so it can't migrate an older database itself.
        let indoorColumn = hasIndoorColumn(db) ? "indoor" : "0"
        let whereClause = sport != nil ? "WHERE sport = ?1" : ""
        let sql = """
        SELECT id, sport, start_unix, end_unix, duration_s, distance_m, elevation_gain_m,
               pool_length_m, laps, stroke, notes, created_unix, \(indoorColumn)
        FROM personal_workouts
        \(whereClause)
        ORDER BY start_unix DESC
        LIMIT \(max(1, limit));
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        if let sport { bindText(stmt, 1, sport.rawValue) }

        var out: [PersonalWorkout] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = readText(stmt, 0),
                  let sportRaw = readText(stmt, 1),
                  let sp = WorkoutSport(rawValue: sportRaw) else { continue }
            out.append(PersonalWorkout(
                id: id,
                sport: sp,
                startUnix: sqlite3_column_double(stmt, 2),
                endUnix: sqlite3_column_double(stmt, 3),
                durationSeconds: sqlite3_column_double(stmt, 4),
                distanceMeters: readOptionalDouble(stmt, 5),
                elevationGainMeters: readOptionalDouble(stmt, 6),
                poolLengthMeters: readOptionalDouble(stmt, 7),
                laps: readOptionalInt(stmt, 8),
                stroke: readText(stmt, 9),
                notes: readText(stmt, 10),
                createdUnix: sqlite3_column_double(stmt, 11),
                indoor: sqlite3_column_int(stmt, 12) != 0
            ))
        }
        return out
    }

    func routePoints(workoutId: String) -> [RoutePoint] {
        lock.lock()
        defer { lock.unlock() }
        let path = pathProvider()
        guard FileManager.default.fileExists(atPath: path) else { return [] }
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            return []
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 5000)

        let sql = """
        SELECT seq, ts_unix, lat, lon, alt_m, speed_mps, horizontal_accuracy_m
        FROM personal_workout_points
        WHERE workout_id = ?1
        ORDER BY seq ASC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, workoutId)

        var out: [RoutePoint] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(RoutePoint(
                seq: Int(sqlite3_column_int(stmt, 0)),
                tsUnix: sqlite3_column_double(stmt, 1),
                lat: sqlite3_column_double(stmt, 2),
                lon: sqlite3_column_double(stmt, 3),
                altMeters: readOptionalDouble(stmt, 4),
                speedMps: readOptionalDouble(stmt, 5),
                horizontalAccuracyMeters: readOptionalDouble(stmt, 6)
            ))
        }
        return out
    }

    func delete(id: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let db = try openWritable()
        defer { sqlite3_close(db) }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM personal_workouts WHERE id = ?1;", -1, &stmt, nil) == SQLITE_OK,
              let stmt else {
            throw StoreError.prepare(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw StoreError.exec(String(cString: sqlite3_errmsg(db)))
        }

        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
    }

    /// Overlay ring-recorded HR, METs, active calories, and skin temperature across
    /// the workout window by querying the separate ring database (`oura.db`) via FFI.
    func ringMetrics(for workout: PersonalWorkout) -> RingWorkoutMetrics? {
        let path = ringDBPathProvider()
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let json = workoutRingMetricsJson(
            dbPath: path,
            startUnix: workout.startUnix,
            endUnix: workout.endUnix
        )
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(RingWorkoutMetrics.self, from: data)
    }

    /// Render a standard GPX 1.1 file for sharing or offline mapping.
    static func makeGPX(workout: PersonalWorkout, points: [RoutePoint]) -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var lines: [String] = [
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
            "<gpx version=\"1.1\" creator=\"Open Oura\" xmlns=\"http://www.topografix.com/GPX/1/1\">",
            "  <metadata>",
            "    <name>\(escapeXML(workout.sport.label)) \(workout.dayYMD) \(workout.startHM)</name>",
            "    <time>\(iso.string(from: workout.startDate))</time>",
            "  </metadata>",
            "  <trk>",
            "    <name>\(escapeXML(workout.sport.label))</name>",
            "    <type>\(workout.sport.rawValue)</type>",
            "    <trkseg>",
        ]
        for pt in points {
            let ts = iso.string(from: Date(timeIntervalSince1970: pt.tsUnix))
            lines.append(String(format: "      <trkpt lat=\"%.7f\" lon=\"%.7f\">", pt.lat, pt.lon))
            if let alt = pt.altMeters {
                lines.append(String(format: "        <ele>%.2f</ele>", alt))
            }
            lines.append("        <time>\(ts)</time>")
            lines.append("      </trkpt>")
        }
        lines.append("    </trkseg>")
        lines.append("  </trk>")
        lines.append("</gpx>")
        return lines.joined(separator: "\n") + "\n"
    }

    private static func escapeXML(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
    }

    private func bindText(_ stmt: OpaquePointer, _ idx: Int32, _ value: String) {
        sqlite3_bind_text(stmt, idx, value, -1, SQLITE_TRANSIENT_DESTRUCTOR)
    }
    private func bindOptionalText(_ stmt: OpaquePointer, _ idx: Int32, _ value: String?) {
        if let value, !value.isEmpty { bindText(stmt, idx, value) }
        else { sqlite3_bind_null(stmt, idx) }
    }
    private func bindOptionalDouble(_ stmt: OpaquePointer, _ idx: Int32, _ value: Double?) {
        if let value, value.isFinite { sqlite3_bind_double(stmt, idx, value) }
        else { sqlite3_bind_null(stmt, idx) }
    }
    private func bindOptionalInt(_ stmt: OpaquePointer, _ idx: Int32, _ value: Int?) {
        if let value { sqlite3_bind_int(stmt, idx, Int32(value)) }
        else { sqlite3_bind_null(stmt, idx) }
    }
    private func readText(_ stmt: OpaquePointer, _ idx: Int32) -> String? {
        guard sqlite3_column_type(stmt, idx) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, idx) else { return nil }
        return String(cString: ptr)
    }
    private func readOptionalDouble(_ stmt: OpaquePointer, _ idx: Int32) -> Double? {
        sqlite3_column_type(stmt, idx) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, idx)
    }
    private func readOptionalInt(_ stmt: OpaquePointer, _ idx: Int32) -> Int? {
        sqlite3_column_type(stmt, idx) == SQLITE_NULL ? nil : Int(sqlite3_column_int(stmt, idx))
    }
}
