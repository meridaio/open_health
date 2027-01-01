import Foundation

/// Lightweight, self-contained snapshot written by the main app and read by
/// Tracen's Home Screen and Lock Screen widgets. All measurements remain in SI
/// (e.g. °C for skin temperature); `unitSystemRaw` tells widgets how to format.
struct WidgetSnapshot: Codable, Equatable, Sendable {
    var updatedAt: Date
    var day: String

    // Readiness
    var grade: String?
    var score: Int?
    var digest: String?

    // Last night's sleep
    var sleepGrade: String?
    var sleepScore: Int?
    var inBedHours: Double?
    var sleepStart: String?
    var sleepEnd: String?
    /// Downsampled 5-minute stages (1=deep, 2=light, 3=rem, 4=wake, 0=gap).
    var hypnogram: [Int]

    // Vitals
    var hrvMs: Double?
    var rhrBpm: Double?
    var skinTempC: Double?
    var spo2Pct: Double?

    // Activity
    var steps: Int?
    var activeKcal: Int?

    // Device
    var batteryPct: Int?
    var lastSyncAt: Date?

    // Formatting preference ("metric" or "imperial")
    var unitSystemRaw: String

    init(
        updatedAt: Date,
        day: String,
        grade: String? = nil,
        score: Int? = nil,
        digest: String? = nil,
        sleepGrade: String? = nil,
        sleepScore: Int? = nil,
        inBedHours: Double? = nil,
        sleepStart: String? = nil,
        sleepEnd: String? = nil,
        hypnogram: [Int] = [],
        hrvMs: Double? = nil,
        rhrBpm: Double? = nil,
        skinTempC: Double? = nil,
        spo2Pct: Double? = nil,
        steps: Int? = nil,
        activeKcal: Int? = nil,
        batteryPct: Int? = nil,
        lastSyncAt: Date? = nil,
        unitSystemRaw: String = "metric"
    ) {
        self.updatedAt = updatedAt
        self.day = day
        self.grade = grade
        self.score = score
        self.digest = digest
        self.sleepGrade = sleepGrade
        self.sleepScore = sleepScore
        self.inBedHours = inBedHours
        self.sleepStart = sleepStart
        self.sleepEnd = sleepEnd
        self.hypnogram = hypnogram
        self.hrvMs = hrvMs
        self.rhrBpm = rhrBpm
        self.skinTempC = skinTempC
        self.spo2Pct = spo2Pct
        self.steps = steps
        self.activeKcal = activeKcal
        self.batteryPct = batteryPct
        self.lastSyncAt = lastSyncAt
        self.unitSystemRaw = unitSystemRaw
    }

    var isImperial: Bool { unitSystemRaw == "imperial" }
    var temperatureUnit: String { isImperial ? "°F" : "°C" }

    var isBatteryLow: Bool { (batteryPct ?? 100) < 20 }
    var isBatteryCritical: Bool { (batteryPct ?? 100) < 10 }

    var formattedScore: String { score.map(String.init) ?? "–" }
    var formattedSleepScore: String { sleepScore.map(String.init) ?? "–" }

    var formattedInBed: String {
        guard let inBedHours, inBedHours.isFinite, inBedHours > 0 else { return "–" }
        return String(format: "%.1fh", inBedHours)
    }

    var formattedHRV: String {
        guard let hrvMs, hrvMs.isFinite else { return "–" }
        return "\(Int(hrvMs.rounded()))"
    }

    var formattedRHR: String {
        guard let rhrBpm, rhrBpm.isFinite else { return "–" }
        return "\(Int(rhrBpm.rounded()))"
    }

    var formattedSkinTemp: String {
        guard let skinTempC, skinTempC.isFinite else { return "–" }
        let display = isImperial ? (skinTempC * 9.0 / 5.0 + 32.0) : skinTempC
        return String(format: "%.1f%@", display, temperatureUnit)
    }

    var formattedSkinTempValue: String {
        guard let skinTempC, skinTempC.isFinite else { return "–" }
        let display = isImperial ? (skinTempC * 9.0 / 5.0 + 32.0) : skinTempC
        return String(format: "%.1f", display)
    }

    var formattedSpO2: String {
        guard let spo2Pct, spo2Pct.isFinite else { return "–" }
        return "\(Int(spo2Pct.rounded()))%"
    }

    var formattedSteps: String {
        guard let steps else { return "–" }
        return steps.formatted()
    }

    var formattedBattery: String {
        guard let batteryPct else { return "–" }
        return "\(max(0, min(100, batteryPct)))%"
    }

    /// Fold 30-second hypnogram epochs into 5-minute blocks (10 epochs per block).
    static func foldToFiveMin(_ epochs: [Int], epochsPerBlock: Int = 10) -> [Int] {
        guard !epochs.isEmpty, epochsPerBlock > 0 else { return [] }
        var out: [Int] = []
        out.reserveCapacity((epochs.count + epochsPerBlock - 1) / epochsPerBlock)
        var index = 0
        while index < epochs.count {
            let end = min(epochs.count, index + epochsPerBlock)
            out.append(dominantStage(in: epochs[index..<end]))
            index = end
        }
        return out
    }

    /// Downsample a stage array to at most `maxBuckets` points while preserving
    /// dominant sleep stages and keeping gaps as `0`.
    static func downsampleHypnogram(_ stages: [Int], maxBuckets: Int = 96) -> [Int] {
        guard !stages.isEmpty, maxBuckets > 0 else { return [] }
        guard stages.count > maxBuckets else { return stages }
        var out: [Int] = []
        out.reserveCapacity(maxBuckets)
        let n = stages.count
        for bucket in 0..<maxBuckets {
            let lo = bucket * n / maxBuckets
            let hi = max(lo + 1, (bucket + 1) * n / maxBuckets)
            out.append(dominantStage(in: stages[lo..<min(hi, n)]))
        }
        return out
    }

    private static func dominantStage(in slice: ArraySlice<Int>) -> Int {
        var counts = [0, 0, 0, 0, 0]
        for code in slice where (1...4).contains(code) {
            counts[code] += 1
        }
        var bestStage = 0
        var bestCount = 0
        // Prefer sleep/wake stages by frequency; break ties deterministically.
        for stage in 1...4 where counts[stage] > bestCount {
            bestCount = counts[stage]
            bestStage = stage
        }
        return bestStage
    }

    static let placeholder = WidgetSnapshot(
        updatedAt: Date(),
        day: "2026-12-30",
        grade: "A",
        score: 88,
        digest: "Solid recovery overnight. Keep intensity steady today.",
        sleepGrade: "A",
        sleepScore: 86,
        inBedHours: 7.6,
        sleepStart: "23:10",
        sleepEnd: "06:46",
        hypnogram: [
            4, 2, 2, 1, 1, 1, 1, 2, 2, 3, 3, 2,
            2, 1, 1, 1, 2, 2, 3, 3, 3, 2, 4, 2,
            2, 1, 1, 2, 2, 3, 3, 3, 2, 2, 2, 3,
            3, 3, 2, 4
        ],
        hrvMs: 64,
        rhrBpm: 52,
        skinTempC: 36.2,
        spo2Pct: 98,
        steps: 7_420,
        activeKcal: 410,
        batteryPct: 68,
        lastSyncAt: Date(),
        unitSystemRaw: "metric"
    )
}

/// Shared persistence layer backed by the App Group container when provisioned,
/// with automatic fallback to `UserDefaults.standard` (e.g. unsigned Simulator CI).
enum WidgetSnapshotStore {
    static let snapshotFileName = "widget-snapshot.json"
    static let defaultsKey = "io.merida.openoura.widgetSnapshot"
    static let defaultAppGroup = "group.io.merida.openoura"

    static func appGroupIdentifier(bundle: Bundle = .main) -> String {
        if let configured = bundle.object(forInfoDictionaryKey: "TracenAppGroup") as? String,
           !configured.isEmpty,
           !configured.contains("$(") {
            return configured
        }
        if let bundleID = bundle.bundleIdentifier,
           !bundleID.isEmpty,
           !bundleID.contains("$(") {
            if bundleID.hasSuffix(".widgets") {
                return "group.\(bundleID.dropLast(".widgets".count))"
            }
            return "group.\(bundleID)"
        }
        return defaultAppGroup
    }

    static func containerURL(appGroup: String? = nil) -> URL? {
        let group = appGroup ?? appGroupIdentifier()
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
    }

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    @discardableResult
    static func save(
        _ snapshot: WidgetSnapshot,
        appGroup: String? = nil,
        defaults: UserDefaults = .standard,
        fileURL: URL? = nil
    ) -> Bool {
        guard let data = try? makeEncoder().encode(snapshot) else { return false }

        if let fileURL {
            do {
                try FileManager.default.createDirectory(
                    at: fileURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try data.write(to: fileURL, options: .atomic)
                return true
            } catch {
                defaults.set(data, forKey: defaultsKey)
                return false
            }
        }

        if let container = containerURL(appGroup: appGroup) {
            let target = container.appendingPathComponent(snapshotFileName)
            do {
                try data.write(to: target, options: .atomic)
                defaults.removeObject(forKey: defaultsKey)
                return true
            } catch {
                // Fall back to UserDefaults below if container write fails.
            }
        }

        defaults.set(data, forKey: defaultsKey)
        return true
    }

    static func load(
        appGroup: String? = nil,
        defaults: UserDefaults = .standard,
        fileURL: URL? = nil
    ) -> WidgetSnapshot? {
        let decoder = makeDecoder()

        if let fileURL {
            if let data = try? Data(contentsOf: fileURL),
               let snapshot = try? decoder.decode(WidgetSnapshot.self, from: data) {
                return snapshot
            }
            if let data = defaults.data(forKey: defaultsKey),
               let snapshot = try? decoder.decode(WidgetSnapshot.self, from: data) {
                return snapshot
            }
            return nil
        }

        if let container = containerURL(appGroup: appGroup) {
            let target = container.appendingPathComponent(snapshotFileName)
            if let data = try? Data(contentsOf: target),
               let snapshot = try? decoder.decode(WidgetSnapshot.self, from: data) {
                return snapshot
            }
        }

        guard let data = defaults.data(forKey: defaultsKey) else { return nil }
        return try? decoder.decode(WidgetSnapshot.self, from: data)
    }
}
