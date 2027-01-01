import Foundation

// ── the shared build_summary() JSON, decoded (same contract as the web client) ──
// SIBLING CLIENT: the web dashboard (dashboard/web/app.js) renders the SAME summary
// JSON. A user-facing change here usually belongs there too — see the feature map in
// docs/clients.md. New computed fields go in crates/oura-summary.

struct Trend: Codable {
    var series: [Double] = []
    var latest: Double? = nil
    var baseline: Double? = nil
    var delta_pct: Double? = nil
}
struct LatestVital: Codable {
    var latest: Double?
    var date: String?
    var hm: String?
    var at_unix: Int64?
}
struct Vitals: Codable { var hrv = Trend(); var rhr = Trend(); var hr: LatestVital? }
// per-night raw signal series (from build_summary event accumulation; each covers the
// whole night so index→time is a shared axis across lanes). Feeds the polysomnograph lanes.
struct NightSeries: Codable {
    var hr: [Double] = []
    var hrv: [Double] = []
    var spo2: [Double] = []
    var temp: [Double] = []
    var motion_time: [Double]? = nil
    var temp_span: [Double]? = nil
    var motion: [Double] = []
}
// Timestamped `[unix_s, value]` pairs per signal from `build_summary` (`series_t`).
struct NightTimedSeries: Codable {
    var hr: [[Double]] = []
    var hrv: [[Double]] = []
    var spo2: [[Double]] = []
    var temp: [[Double]] = []
    var motion: [[Double]] = []
}
struct NightRow: Codable, Identifiable {
    var date: String?; var ymd: String?; var start_ds: Int64?; var end_ds: Int64?
    var raw_start_ds: Int64?; var raw_end_ds: Int64?; var bedtime_adjusted: Bool?
    var bedtime_manual: Bool?
    var raw_start: String?; var raw_end: String?
    var start: String?; var end: String?
    // supplied by the shared brain: the morning you woke (day the night belongs to),
    // absolute bounds, and how the ring clock was tied to wall time for this night.
    var wake_ymd: String?; var start_unix: Int64?; var end_unix: Int64?; var clock_source: String?
    var in_bed_h: Double?; var hrv_ms: Double?; var rhr: Double?
    var skin_temp: Double?; var spo2_mean: Double?
    // present when the ring sent its own sleep staging: per-30s stage codes
    // 1=deep 2=light 3=rem 4=wake, the stage percentages, and efficiency.
    var deep_pct: Double?; var light_pct: Double?; var rem_pct: Double?
    var wake_pct: Double?; var efficiency: Double?
    var stages: [Int]? = nil
    var stages_full: [Int]? = nil
    var staging_source: String? = nil
    /// How sure our own stager was, averaged over the night.
    var staging_confidence_pct: Double? = nil
    /// Oura's staging of the same night, when the ring sent one, and how far it agrees.
    var staging_reference: StagingReference? = nil
    /// The official app's main chart: 30 s stages folded into 5-minute blocks.
    var stages_5min: [Int]? = nil
    /// Wall-clock start (unix s) of the first staged epoch.
    var stages_t0_unix: Double? = nil
    var staging_coverage_pct: Double? = nil
    var staging_complete: Bool? = nil
    var captured_unix: Int64? = nil
    var hypnogram: [Int]? { stages_full ?? stages }
    /// Stages for metrics: final hypnograms (Oura or open_sleep) verbatim, our signal
    /// estimate smoothed (mirrors oura-summary's is_final_staging / smooth_stages split).
    var analysisStages: [Int] {
        let st = hypnogram ?? []
        return Sleep.isFinalStaging(staging_source) ? st : Sleep.smooth(st, 5)
    }
    var stagingComplete: Bool { staging_complete ?? (hypnogram?.allSatisfy { (1...4).contains($0) } ?? false) }
    var durationS: Double {
        if let start_unix, let end_unix { return Double(end_unix - start_unix) }
        return (in_bed_h ?? 0) * 3600
    }
    var series: NightSeries? = nil
    var series_t: NightTimedSeries? = nil
    var autonomic: StageAutonomic? = nil
    /// Nightly respiratory rate (breaths/min), the ring's own per-window estimate.
    var breath_rate: Double? = nil
    var sleep_score: SleepScore? = nil
    var id: String { (date ?? "") + (start ?? "") }
    /// Stages for the small charts on the home and All days.
    var chartStages: [Int] { stages_5min ?? hypnogram ?? [] }
    var hasHypnogram: Bool { (hypnogram?.count ?? 0) > 1 }
    var isBedtimeManual: Bool { bedtime_manual ?? false }
}
struct StagingReference: Codable { var source: String?; var agreement_pct: Double? }

/// One component of the literature-based sleep score, with the paper behind it.
struct SleepScoreComponent: Codable, Identifiable {
    var key: String
    var score: Double
    var grade: String? = nil
    var weight: Double
    var detail: [String: JSONValue]?
    var id: String { key }
    var label: String {
        switch key {
        case "duration": return "duration"
        case "efficiency": return "efficiency"
        case "onset_latency": return "time to fall asleep"
        case "waso": return "awake during the night"
        case "awakenings": return "awakenings (>5 min)"
        case "architecture": return "stage balance"
        case "physiology": return "heart & HRV"
        default: return key
        }
    }
}

/// A sleep score computed from published norms rather than from Oura's model — every
/// threshold in it traces to a paper. See `oura-summary/src/sleep_score.rs`.
struct SleepScore: Codable {
    var score: Double
    var grade: String? = nil
    var components: [SleepScoreComponent] = []
    var basis: String?
}

/// Minimal JSON value, so a component's `detail` can be carried through and read
/// without the app needing to know every key the Rust side might add.
enum JSONValue: Codable {
    case string(String), number(Double), bool(Bool), array([JSONValue]), null
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .null }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
    var text: String {
        switch self {
        case .string(let v): return v
        case .number(let v): return v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v)
        case .bool(let v): return v ? "yes" : "no"
        case .array(let v): return v.map(\.text).joined(separator: "–")
        case .null: return "—"
        }
    }
}

struct DailyStat: Codable { var active_kcal: Double?; var total_kcal: Double?; var steps: Double?; var distance_m: Double? }
struct Profile: Codable { var sex: String?; var age: Double?; var height_m: Double?; var weight_kg: Double?; var ring_size: Double? }
struct Fitness: Codable { var vo2max: Double? }
struct SleepDebtDay: Codable, Identifiable {
    var date: String
    var total_sleep_min: Double?
    var sleep_need_min: Double
    var shortfall_min: Double?
    var cumulative_debt_min: Double?
    var valid_days: Int
    var id: String { date }
}
struct SleepDebtSummary: Codable {
    var debt_min: Double = 0
    var recent_shortfall_min: Double = 0
    var valid: Bool = false
    var need_h: Double = 8
    var valid_days: Int = 0
    var window_days: Int = 14
    var state: String = "none"
    var days: [SleepDebtDay] = []
}
struct Device: Codable {
    var serial: String?; var firmware: String?
    var battery_pct: Int?
    var battery_v: Double?
    var battery_recorded: String?
    var battery_recorded_hm: String?
    var battery_fresh_hours: Double?
    var days_of_data: Double?; var elapsed_days: Double?
    var observed_days: Int?; var observed_coverage_days: Double?
    var nights: Int?
    var total_events: Int?; var raw_events: Int?; var decoded_events: Int?
    var synced: String?; var synced_hm: String?
}
// Symptom Radar: the summary's `symptoms` block, last night against your own baseline
// (crates/oura-summary/src/symptoms.rs).
struct IllnessBiomarker: Identifiable, Codable {
    let type: String        // AverageBreath | LowestHeartRate | AverageHrv | TemperatureDeviation
    let value: Double
    let lower: Double
    let upper: Double
    let indicatesSymptoms: Bool
    let reason: String?     // "ELEVATED" | "DECREASED" | nil
    var id: String { type }
}
struct IllnessResult: Codable {
    var available: Bool
    var status: String          // NO_SIGNS | MINOR_SIGNS | MAJOR_SIGNS | MISSING_LAST_NIGHT_SLEEP | MISSING_SLEEP_DATA
    var trafficLight: String     // NO_SIGNS | MINOR_SIGNS | MAJOR_SIGNS
    var score: Double
    var decision: Int
    var date: String
    var daysWithData: Int
    var biomarkers: [IllnessBiomarker]
}

/// Per-boot ring clock diagnostics from the shared brain (`clock` in the summary JSON).
struct ClockEpoch: Codable {
    var min_ds: Int64?; var max_ds: Int64?; var span_h: Double?
    var capture_min: Int64?; var capture_max: Int64?
    var anchors: Int?; var anchor_sources: [String]?; var latest_anchor_unix: Int64?
}
struct UndatedReasonEntry: Codable, Equatable {
    var reason: String?
    var count: Int?
    var span_h: Double?
    var recoverable: Bool?
    var message: String?
}
struct ClockDiag: Codable {
    var epochs: [ClockEpoch] = []
    var warnings: [String] = []
    var undated_reason_entries: [UndatedReasonEntry] = []
    var undated_nights: [UndatedNight] = []
    var undated_reasons: [String: Int]? {
        var counts: [String: Int] = [:]
        for entry in undated_reason_entries {
            guard let reason = entry.reason, let count = entry.count else { continue }
            counts[reason, default: 0] += count
        }
        return counts.isEmpty ? nil : counts
    }

    enum CodingKeys: String, CodingKey {
        case epochs, warnings, undated_reasons, undated_nights
    }

    init(epochs: [ClockEpoch] = [], warnings: [String] = [],
         undated_reasons: [UndatedReasonEntry] = [], undated_nights: [UndatedNight] = []) {
        self.epochs = epochs
        self.warnings = warnings
        self.undated_reason_entries = undated_reasons
        self.undated_nights = undated_nights
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        epochs = (try? c.decodeIfPresent([ClockEpoch].self, forKey: .epochs)) ?? []
        warnings = (try? c.decodeIfPresent([String].self, forKey: .warnings)) ?? []
        if let arr = try? c.decodeIfPresent([UndatedReasonEntry].self, forKey: .undated_reasons) {
            undated_reason_entries = arr
        } else if let dict = try? c.decodeIfPresent([String: Int].self, forKey: .undated_reasons) {
            undated_reason_entries = dict.keys.sorted().map { k in
                UndatedReasonEntry(reason: k, count: dict[k])
            }
        } else {
            undated_reason_entries = []
        }
        undated_nights = (try? c.decodeIfPresent([UndatedNight].self, forKey: .undated_nights)) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(epochs, forKey: .epochs)
        try c.encode(warnings, forKey: .warnings)
        try c.encode(undated_reason_entries, forKey: .undated_reasons)
        try c.encode(undated_nights, forKey: .undated_nights)
    }
}
struct UndatedNight: Codable {
    var start_ds: Int64?; var end_ds: Int64?; var in_bed_h: Double?
    var captured_unix: Int64?; var source: String?
    var reason: String?; var recoverable: Bool?
}
/// One of the five stats behind Readiness. Everything but the name is null while the ring
/// has too little history. See `oura-summary/src/readiness.rs`.
struct GradedStat: Codable, Identifiable {
    var key: String
    var score: Double?
    var grade: String?
    var note: String?
    var paused: Bool? = nil
    var id: String { key }
    var isPaused: Bool { paused ?? false }
    var name: String { Obs.sentence(key) }
    var spoken: String {
        if isPaused { return "Paused during Rest Mode" }
        return score.map { "Grade \(grade ?? ""), \(Int($0))" } ?? "No grade yet"
    }
    /// What to say in place of a note while there is no score.
    var missing: String {
        if isPaused { return note ?? "Paused during Rest Mode" }
        switch key {
        case "rest": return "Needs 5 nights in the past 2 weeks"
        case "recovery": return "Needs 5 earlier nights to compare with"
        case "activity": return "Needs a full day with the ring on"
        case "fitness": return "Needs a week of nights and days with the ring on"
        default: return "No score for this night"
        }
    }
}

struct ReadinessDay: Codable, Identifiable {
    /// The morning you woke up.
    var date: String
    var score: Double?
    var grade: String?
    var rest_mode: Bool? = nil
    var rest_reason: String? = nil
    var stats: [GradedStat] = []
    var id: String { date }
    var isRestMode: Bool { rest_mode ?? false }
    func stat(_ key: String) -> GradedStat? { stats.first { $0.key == key } }
    var explanation: String {
        let known = stats.filter { $0.score != nil }.count
        if isRestMode {
            let reason = rest_reason.map { Obs.sentence($0) } ?? "Rest"
            return "Rest Mode (\(reason)): Activity and Fitness paused, baselines protected"
        }
        if score == nil { return "Needs last night and at least three stats" }
        return known == stats.count ? "The average of your five stats" : "The average of the \(known) stats known so far"
    }
}
struct StressDay: Codable, Identifiable, Equatable {
    var date: String
    var stressed_min: Int = 0
    var engaged_min: Int = 0
    var relaxed_min: Int = 0
    var restored_min: Int = 0
    var valid_samples: Int = 0
    var rejected_active_samples: Int = 0
    var mean_hrv_ms: Double?
    var baseline_hrv_ms: Double?
    var baseline_source: String?
    var source: String?
    var status: String = "no_data"
    /// Each point is `[unix_s, intensity (0..100), zone_code (0..3)]`.
    var samples: [[Double]] = []
    var id: String { date }
    var totalMinutes: Int { stressed_min + engaged_min + relaxed_min + restored_min }

    enum CodingKeys: String, CodingKey {
        case date, stressed_min, engaged_min, relaxed_min, restored_min
        case valid_samples, rejected_active_samples, mean_hrv_ms, baseline_hrv_ms
        case baseline_source, source, status, samples
    }

    init(
        date: String,
        stressed_min: Int = 0,
        engaged_min: Int = 0,
        relaxed_min: Int = 0,
        restored_min: Int = 0,
        valid_samples: Int = 0,
        rejected_active_samples: Int = 0,
        mean_hrv_ms: Double? = nil,
        baseline_hrv_ms: Double? = nil,
        baseline_source: String? = nil,
        source: String? = nil,
        status: String = "no_data",
        samples: [[Double]] = []
    ) {
        self.date = date
        self.stressed_min = stressed_min
        self.engaged_min = engaged_min
        self.relaxed_min = relaxed_min
        self.restored_min = restored_min
        self.valid_samples = valid_samples
        self.rejected_active_samples = rejected_active_samples
        self.mean_hrv_ms = mean_hrv_ms
        self.baseline_hrv_ms = baseline_hrv_ms
        self.baseline_source = baseline_source
        self.source = source
        self.status = status
        self.samples = samples
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        date = (try? c.decode(String.self, forKey: .date)) ?? ""
        stressed_min = (try? c.decodeIfPresent(Int.self, forKey: .stressed_min)) ?? 0
        engaged_min = (try? c.decodeIfPresent(Int.self, forKey: .engaged_min)) ?? 0
        relaxed_min = (try? c.decodeIfPresent(Int.self, forKey: .relaxed_min)) ?? 0
        restored_min = (try? c.decodeIfPresent(Int.self, forKey: .restored_min)) ?? 0
        valid_samples = (try? c.decodeIfPresent(Int.self, forKey: .valid_samples)) ?? 0
        rejected_active_samples = (try? c.decodeIfPresent(Int.self, forKey: .rejected_active_samples)) ?? 0
        mean_hrv_ms = try? c.decodeIfPresent(Double.self, forKey: .mean_hrv_ms)
        baseline_hrv_ms = try? c.decodeIfPresent(Double.self, forKey: .baseline_hrv_ms)
        baseline_source = try? c.decodeIfPresent(String.self, forKey: .baseline_source)
        source = try? c.decodeIfPresent(String.self, forKey: .source)
        status = (try? c.decodeIfPresent(String.self, forKey: .status)) ?? "no_data"
        samples = (try? c.decodeIfPresent([[Double]].self, forKey: .samples)) ?? []
    }
}

struct StressSummary: Codable, Equatable {
    var has_daytime_data: Bool = false
    var baseline_hrv_ms: Double?
    var night_baseline_hrv_ms: Double?
    var baseline_source: String?
    var daily: [String: StressDay] = [:]

    enum CodingKeys: String, CodingKey {
        case has_daytime_data, baseline_hrv_ms, night_baseline_hrv_ms, baseline_source, daily
    }

    init(
        has_daytime_data: Bool = false,
        baseline_hrv_ms: Double? = nil,
        night_baseline_hrv_ms: Double? = nil,
        baseline_source: String? = nil,
        daily: [String: StressDay] = [:]
    ) {
        self.has_daytime_data = has_daytime_data
        self.baseline_hrv_ms = baseline_hrv_ms
        self.night_baseline_hrv_ms = night_baseline_hrv_ms
        self.baseline_source = baseline_source
        self.daily = daily
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        has_daytime_data = (try? c.decodeIfPresent(Bool.self, forKey: .has_daytime_data)) ?? false
        baseline_hrv_ms = try? c.decodeIfPresent(Double.self, forKey: .baseline_hrv_ms)
        night_baseline_hrv_ms = try? c.decodeIfPresent(Double.self, forKey: .night_baseline_hrv_ms)
        baseline_source = try? c.decodeIfPresent(String.self, forKey: .baseline_source)
        daily = (try? c.decodeIfPresent([String: StressDay].self, forKey: .daily)) ?? [:]
    }
}

struct ResilienceAxis: Codable, Equatable {
    var score: Double?
    var grade: String?
    var valid_days: Int?
    var valid_nights: Int?
    var avg_stressed_min: Double?
    var avg_restored_min: Double?
    var avg_hrv_ms: Double?
    var avg_rhr_bpm: Double?
    var avg_sleep_score: Double?
    var note: String?
}

struct ResiliencePoint: Codable, Identifiable, Equatable {
    var date: String
    var score: Double?
    var grade: String?
    var level: String?
    var daytime_score: Double?
    var nighttime_score: Double?
    var id: String { date }
}

struct ResilienceSummary: Codable, Equatable {
    var available: Bool = false
    var provisional: Bool = false
    var status: String = "building"
    var date: String?
    var score: Double?
    var grade: String?
    var level: String?
    var window_days: Int = 14
    var min_days: Int = 5
    var days_with_data: Int = 0
    var daytime: ResilienceAxis?
    var nighttime: ResilienceAxis?
    var explanation: String?
    var trend: [ResiliencePoint] = []

    enum CodingKeys: String, CodingKey {
        case available, provisional, status, date, score, grade, level
        case window_days, min_days, days_with_data, daytime, nighttime, explanation, trend
    }

    init(
        available: Bool = false,
        provisional: Bool = false,
        status: String = "building",
        date: String? = nil,
        score: Double? = nil,
        grade: String? = nil,
        level: String? = nil,
        window_days: Int = 14,
        min_days: Int = 5,
        days_with_data: Int = 0,
        daytime: ResilienceAxis? = nil,
        nighttime: ResilienceAxis? = nil,
        explanation: String? = nil,
        trend: [ResiliencePoint] = []
    ) {
        self.available = available
        self.provisional = provisional
        self.status = status
        self.date = date
        self.score = score
        self.grade = grade
        self.level = level
        self.window_days = window_days
        self.min_days = min_days
        self.days_with_data = days_with_data
        self.daytime = daytime
        self.nighttime = nighttime
        self.explanation = explanation
        self.trend = trend
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        available = (try? c.decodeIfPresent(Bool.self, forKey: .available)) ?? false
        provisional = (try? c.decodeIfPresent(Bool.self, forKey: .provisional)) ?? false
        status = (try? c.decodeIfPresent(String.self, forKey: .status)) ?? "building"
        date = try? c.decodeIfPresent(String.self, forKey: .date)
        score = try? c.decodeIfPresent(Double.self, forKey: .score)
        grade = try? c.decodeIfPresent(String.self, forKey: .grade)
        level = try? c.decodeIfPresent(String.self, forKey: .level)
        window_days = (try? c.decodeIfPresent(Int.self, forKey: .window_days)) ?? 14
        min_days = (try? c.decodeIfPresent(Int.self, forKey: .min_days)) ?? 5
        days_with_data = (try? c.decodeIfPresent(Int.self, forKey: .days_with_data)) ?? 0
        daytime = try? c.decodeIfPresent(ResilienceAxis.self, forKey: .daytime)
        nighttime = try? c.decodeIfPresent(ResilienceAxis.self, forKey: .nighttime)
        explanation = try? c.decodeIfPresent(String.self, forKey: .explanation)
        trend = (try? c.decodeIfPresent([ResiliencePoint].self, forKey: .trend)) ?? []
    }
}

// MARK: - Rest Mode & Circadian Rhythm (crates/oura-summary/src/{rest_mode,circadian}.rs)

struct RestPeriod: Codable, Identifiable, Equatable {
    var id: String
    var start_day: String
    var end_day: String?
    var reason: String
    var note: String?

    var isOngoing: Bool { end_day == nil || end_day?.isEmpty == true }
    var reasonLabel: String {
        switch reason.lowercased() {
        case "sick": return "Sick"
        case "injured": return "Injured"
        case "travel": return "Travel"
        default: return "Rest"
        }
    }
}

struct RestModeSummary: Codable, Equatable {
    var active: Bool = false
    var reference_day: String?
    var current: RestPeriod?
    var history: [RestPeriod] = []
    var suggest_rest_mode: Bool = false
    var suggestion_reason: String?
    var excluded_days_count: Int = 0

    enum CodingKeys: String, CodingKey {
        case active, reference_day, current, history, suggest_rest_mode, suggestion_reason, excluded_days_count
    }

    init(
        active: Bool = false,
        reference_day: String? = nil,
        current: RestPeriod? = nil,
        history: [RestPeriod] = [],
        suggest_rest_mode: Bool = false,
        suggestion_reason: String? = nil,
        excluded_days_count: Int = 0
    ) {
        self.active = active
        self.reference_day = reference_day
        self.current = current
        self.history = history
        self.suggest_rest_mode = suggest_rest_mode
        self.suggestion_reason = suggestion_reason
        self.excluded_days_count = excluded_days_count
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        active = (try? c.decodeIfPresent(Bool.self, forKey: .active)) ?? false
        reference_day = try? c.decodeIfPresent(String.self, forKey: .reference_day)
        current = try? c.decodeIfPresent(RestPeriod.self, forKey: .current)
        history = (try? c.decodeIfPresent([RestPeriod].self, forKey: .history)) ?? []
        suggest_rest_mode = (try? c.decodeIfPresent(Bool.self, forKey: .suggest_rest_mode)) ?? false
        suggestion_reason = try? c.decodeIfPresent(String.self, forKey: .suggestion_reason)
        excluded_days_count = (try? c.decodeIfPresent(Int.self, forKey: .excluded_days_count)) ?? 0
    }
}

struct CircadianSRIPoint: Codable, Identifiable, Equatable {
    var date: String
    var score: Double
    var grade: String?
    var pairs: Int
    var id: String { date }
}

struct CircadianSRI: Codable, Equatable {
    var available: Bool = false
    var score: Double?
    var grade: String?
    var pairs: Int = 0
    var min_pairs: Int = 5
    var resolution_min: Int = 5
    var history: [CircadianSRIPoint] = []

    enum CodingKeys: String, CodingKey {
        case available, score, grade, pairs, min_pairs, resolution_min, history
    }

    init(
        available: Bool = false,
        score: Double? = nil,
        grade: String? = nil,
        pairs: Int = 0,
        min_pairs: Int = 5,
        resolution_min: Int = 5,
        history: [CircadianSRIPoint] = []
    ) {
        self.available = available
        self.score = score
        self.grade = grade
        self.pairs = pairs
        self.min_pairs = min_pairs
        self.resolution_min = resolution_min
        self.history = history
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        available = (try? c.decodeIfPresent(Bool.self, forKey: .available)) ?? false
        score = try? c.decodeIfPresent(Double.self, forKey: .score)
        grade = try? c.decodeIfPresent(String.self, forKey: .grade)
        pairs = (try? c.decodeIfPresent(Int.self, forKey: .pairs)) ?? 0
        min_pairs = (try? c.decodeIfPresent(Int.self, forKey: .min_pairs)) ?? 5
        resolution_min = (try? c.decodeIfPresent(Int.self, forKey: .resolution_min)) ?? 5
        history = (try? c.decodeIfPresent([CircadianSRIPoint].self, forKey: .history)) ?? []
    }
}

struct CircadianConsistency: Codable, Equatable {
    var available: Bool = false
    var midpoint_hm: String?
    var midpoint_min: Double?
    var bedtime_mean_hm: String?
    var bedtime_sd_min: Double?
    var wake_mean_hm: String?
    var wake_sd_min: Double?
    var weekday_midpoint_hm: String?
    var weekend_midpoint_hm: String?
    var weekday_count: Int = 0
    var weekend_count: Int = 0
    var social_jetlag_min: Double?
    var social_jetlag_abs_min: Double?

    enum CodingKeys: String, CodingKey {
        case available, midpoint_hm, midpoint_min, bedtime_mean_hm, bedtime_sd_min
        case wake_mean_hm, wake_sd_min, weekday_midpoint_hm, weekend_midpoint_hm
        case weekday_count, weekend_count, social_jetlag_min, social_jetlag_abs_min
    }

    init(
        available: Bool = false,
        midpoint_hm: String? = nil,
        midpoint_min: Double? = nil,
        bedtime_mean_hm: String? = nil,
        bedtime_sd_min: Double? = nil,
        wake_mean_hm: String? = nil,
        wake_sd_min: Double? = nil,
        weekday_midpoint_hm: String? = nil,
        weekend_midpoint_hm: String? = nil,
        weekday_count: Int = 0,
        weekend_count: Int = 0,
        social_jetlag_min: Double? = nil,
        social_jetlag_abs_min: Double? = nil
    ) {
        self.available = available
        self.midpoint_hm = midpoint_hm
        self.midpoint_min = midpoint_min
        self.bedtime_mean_hm = bedtime_mean_hm
        self.bedtime_sd_min = bedtime_sd_min
        self.wake_mean_hm = wake_mean_hm
        self.wake_sd_min = wake_sd_min
        self.weekday_midpoint_hm = weekday_midpoint_hm
        self.weekend_midpoint_hm = weekend_midpoint_hm
        self.weekday_count = weekday_count
        self.weekend_count = weekend_count
        self.social_jetlag_min = social_jetlag_min
        self.social_jetlag_abs_min = social_jetlag_abs_min
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        available = (try? c.decodeIfPresent(Bool.self, forKey: .available)) ?? false
        midpoint_hm = try? c.decodeIfPresent(String.self, forKey: .midpoint_hm)
        midpoint_min = try? c.decodeIfPresent(Double.self, forKey: .midpoint_min)
        bedtime_mean_hm = try? c.decodeIfPresent(String.self, forKey: .bedtime_mean_hm)
        bedtime_sd_min = try? c.decodeIfPresent(Double.self, forKey: .bedtime_sd_min)
        wake_mean_hm = try? c.decodeIfPresent(String.self, forKey: .wake_mean_hm)
        wake_sd_min = try? c.decodeIfPresent(Double.self, forKey: .wake_sd_min)
        weekday_midpoint_hm = try? c.decodeIfPresent(String.self, forKey: .weekday_midpoint_hm)
        weekend_midpoint_hm = try? c.decodeIfPresent(String.self, forKey: .weekend_midpoint_hm)
        weekday_count = (try? c.decodeIfPresent(Int.self, forKey: .weekday_count)) ?? 0
        weekend_count = (try? c.decodeIfPresent(Int.self, forKey: .weekend_count)) ?? 0
        social_jetlag_min = try? c.decodeIfPresent(Double.self, forKey: .social_jetlag_min)
        social_jetlag_abs_min = try? c.decodeIfPresent(Double.self, forKey: .social_jetlag_abs_min)
    }
}

struct CircadianTempNadirPoint: Codable, Identifiable, Equatable {
    var date: String
    var hm: String
    var minute_of_day: Double
    var temp_c: Double
    var id: String { date }
}

struct CircadianTempNadir: Codable, Equatable {
    var available: Bool = false
    var median_hm: String?
    var median_min: Double?
    var drift_min: Double?
    var valid_nights: Int = 0
    var min_nights: Int = 3
    var note: String?
    var history: [CircadianTempNadirPoint] = []

    enum CodingKeys: String, CodingKey {
        case available, median_hm, median_min, drift_min, valid_nights, min_nights, note, history
    }

    init(
        available: Bool = false,
        median_hm: String? = nil,
        median_min: Double? = nil,
        drift_min: Double? = nil,
        valid_nights: Int = 0,
        min_nights: Int = 3,
        note: String? = nil,
        history: [CircadianTempNadirPoint] = []
    ) {
        self.available = available
        self.median_hm = median_hm
        self.median_min = median_min
        self.drift_min = drift_min
        self.valid_nights = valid_nights
        self.min_nights = min_nights
        self.note = note
        self.history = history
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        available = (try? c.decodeIfPresent(Bool.self, forKey: .available)) ?? false
        median_hm = try? c.decodeIfPresent(String.self, forKey: .median_hm)
        median_min = try? c.decodeIfPresent(Double.self, forKey: .median_min)
        drift_min = try? c.decodeIfPresent(Double.self, forKey: .drift_min)
        valid_nights = (try? c.decodeIfPresent(Int.self, forKey: .valid_nights)) ?? 0
        min_nights = (try? c.decodeIfPresent(Int.self, forKey: .min_nights)) ?? 3
        note = try? c.decodeIfPresent(String.self, forKey: .note)
        history = (try? c.decodeIfPresent([CircadianTempNadirPoint].self, forKey: .history)) ?? []
    }
}

struct CircadianBedtimeWindow: Codable, Equatable {
    var available: Bool = false
    var start_hm: String?
    var end_hm: String?
    var center_hm: String?
    var target_wake_hm: String?
    var sleep_need_h: Double = 8.0
    var debt_shift_min: Int = 0
    var reason: String?

    enum CodingKeys: String, CodingKey {
        case available, start_hm, end_hm, center_hm, target_wake_hm, sleep_need_h, debt_shift_min, reason
    }

    init(
        available: Bool = false,
        start_hm: String? = nil,
        end_hm: String? = nil,
        center_hm: String? = nil,
        target_wake_hm: String? = nil,
        sleep_need_h: Double = 8.0,
        debt_shift_min: Int = 0,
        reason: String? = nil
    ) {
        self.available = available
        self.start_hm = start_hm
        self.end_hm = end_hm
        self.center_hm = center_hm
        self.target_wake_hm = target_wake_hm
        self.sleep_need_h = sleep_need_h
        self.debt_shift_min = debt_shift_min
        self.reason = reason
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        available = (try? c.decodeIfPresent(Bool.self, forKey: .available)) ?? false
        start_hm = try? c.decodeIfPresent(String.self, forKey: .start_hm)
        end_hm = try? c.decodeIfPresent(String.self, forKey: .end_hm)
        center_hm = try? c.decodeIfPresent(String.self, forKey: .center_hm)
        target_wake_hm = try? c.decodeIfPresent(String.self, forKey: .target_wake_hm)
        sleep_need_h = (try? c.decodeIfPresent(Double.self, forKey: .sleep_need_h)) ?? 8.0
        debt_shift_min = (try? c.decodeIfPresent(Int.self, forKey: .debt_shift_min)) ?? 0
        reason = try? c.decodeIfPresent(String.self, forKey: .reason)
    }
}

struct CircadianScheduleNight: Codable, Identifiable, Equatable {
    var date: String
    var start_hm: String
    var end_hm: String
    var start_hour: Double
    var end_hour: Double
    var midpoint_hm: String
    var duration_h: Double
    var is_weekend: Bool = false
    var is_rest_day: Bool = false
    var id: String { date }
}

struct CircadianSummary: Codable, Equatable {
    var available: Bool = false
    var window_days: Int = 14
    var nights_count: Int = 0
    var sri = CircadianSRI()
    var consistency = CircadianConsistency()
    var temp_nadir = CircadianTempNadir()
    var bedtime_window = CircadianBedtimeWindow()
    var schedule: [CircadianScheduleNight] = []

    enum CodingKeys: String, CodingKey {
        case available, window_days, nights_count, sri, consistency, temp_nadir, bedtime_window, schedule
    }

    init(
        available: Bool = false,
        window_days: Int = 14,
        nights_count: Int = 0,
        sri: CircadianSRI = CircadianSRI(),
        consistency: CircadianConsistency = CircadianConsistency(),
        temp_nadir: CircadianTempNadir = CircadianTempNadir(),
        bedtime_window: CircadianBedtimeWindow = CircadianBedtimeWindow(),
        schedule: [CircadianScheduleNight] = []
    ) {
        self.available = available
        self.window_days = window_days
        self.nights_count = nights_count
        self.sri = sri
        self.consistency = consistency
        self.temp_nadir = temp_nadir
        self.bedtime_window = bedtime_window
        self.schedule = schedule
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        available = (try? c.decodeIfPresent(Bool.self, forKey: .available)) ?? false
        window_days = (try? c.decodeIfPresent(Int.self, forKey: .window_days)) ?? 14
        nights_count = (try? c.decodeIfPresent(Int.self, forKey: .nights_count)) ?? 0
        sri = (try? c.decodeIfPresent(CircadianSRI.self, forKey: .sri)) ?? CircadianSRI()
        consistency = (try? c.decodeIfPresent(CircadianConsistency.self, forKey: .consistency)) ?? CircadianConsistency()
        temp_nadir = (try? c.decodeIfPresent(CircadianTempNadir.self, forKey: .temp_nadir)) ?? CircadianTempNadir()
        bedtime_window = (try? c.decodeIfPresent(CircadianBedtimeWindow.self, forKey: .bedtime_window)) ?? CircadianBedtimeWindow()
        schedule = (try? c.decodeIfPresent([CircadianScheduleNight].self, forKey: .schedule)) ?? []
    }

    /// Nocturnal axis bounds `[minHour, maxHour]` in unwrapped hours (`20:00 -> 10:00` minimum).
    var scheduleAxis: (minHour: Double, maxHour: Double) {
        var lo = 20.0
        var hi = 34.0
        for row in schedule {
            lo = min(lo, floor(row.start_hour))
            hi = max(hi, ceil(row.end_hour))
        }
        lo = max(12.0, lo)
        hi = min(40.0, max(lo + 8.0, hi))
        return (lo, hi)
    }

    static func signedMinutesText(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "–" }
        let rounded = Int(value.rounded())
        if rounded == 0 { return "0 min" }
        return "\(rounded > 0 ? "+" : "−")\(abs(rounded)) min"
    }

    static func clockLabel(forUnwrappedHour hour: Double) -> String {
        let wrapped = ((Int(hour.rounded()) % 24) + 24) % 24
        return String(format: "%02d:00", wrapped)
    }
}

struct Summary: Codable {
    var tz: Double?
    var digest: String?
    var device: Device?
    var nights: [NightRow] = []
    var clock: ClockDiag?
    var vitals = Vitals()
    var activity_profile: [String: [Double]] = [:]   // date → 96 × 15-min mean MET-above-rest
    var activity_daily: [String: DailyStat] = [:]     // date → steps / active-kcal / total-kcal
    var profile: Profile?
    var fitness: Fitness?
    var sleepDebt: SleepDebtSummary?
    var symptoms: IllnessResult?
    /// Graded mornings, oldest first.
    var readiness: [ReadinessDay] = []
    var restMode: RestModeSummary?
    var circadian: CircadianSummary?
    var stress: StressSummary?
    var resilience: ResilienceSummary?
    var error: String?
    enum CodingKeys: String, CodingKey {
        case tz, digest, device, nights, clock, vitals, activity_profile, activity_daily, profile, fitness, error
        case symptoms, readiness, circadian, stress, resilience
        case restMode = "rest_mode"
        case sleepDebt = "sleep_debt"
    }
    init() {}
    init(nights: [NightRow]) { self.nights = nights }
    init(error: String) { self.error = error }
    /// Every key is optional so the core's `{"error": "…"}` payload decodes into a
    /// Summary that carries the message instead of a generic "decode failed".
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tz = try? c.decodeIfPresent(Double.self, forKey: .tz)
        digest = try? c.decodeIfPresent(String.self, forKey: .digest)
        device = try? c.decodeIfPresent(Device.self, forKey: .device)
        nights = (try? c.decodeIfPresent([NightRow].self, forKey: .nights)) ?? []
        clock = try? c.decodeIfPresent(ClockDiag.self, forKey: .clock)
        vitals = (try? c.decodeIfPresent(Vitals.self, forKey: .vitals)) ?? Vitals()
        activity_profile = (try? c.decodeIfPresent([String: [Double]].self, forKey: .activity_profile)) ?? [:]
        activity_daily = (try? c.decodeIfPresent([String: DailyStat].self, forKey: .activity_daily)) ?? [:]
        profile = try? c.decodeIfPresent(Profile.self, forKey: .profile)
        fitness = try? c.decodeIfPresent(Fitness.self, forKey: .fitness)
        sleepDebt = try? c.decodeIfPresent(SleepDebtSummary.self, forKey: .sleepDebt)
        symptoms = try? c.decodeIfPresent(IllnessResult.self, forKey: .symptoms)
        readiness = (try? c.decodeIfPresent([ReadinessDay].self, forKey: .readiness)) ?? []
        restMode = try? c.decodeIfPresent(RestModeSummary.self, forKey: .restMode)
        circadian = try? c.decodeIfPresent(CircadianSummary.self, forKey: .circadian)
        stress = try? c.decodeIfPresent(StressSummary.self, forKey: .stress)
        resilience = try? c.decodeIfPresent(ResilienceSummary.self, forKey: .resilience)
        error = try? c.decodeIfPresent(String.self, forKey: .error)
    }
    /// recent days (newest first) that have a movement profile.
    var activeDays: [String] { activity_profile.keys.sorted(by: >) }
}

extension Summary {
    // The calendar date you WOKE from a night. Nights are labelled by onset date (the
    // evening you went to bed), so an overnight sleep crossing midnight belongs to the
    // next day's morning. Pairing a day with the sleep you woke from — not the sleep you
    // started that evening — is what makes "night + activity of the day" one coherent
    // day. Kept identical to the web dashboard's wakeYmd().
    func wakeYmd(_ n: NightRow) -> String? {
        if let wake = n.wake_ymd { return wake }
        // Older cached summaries predate `wake_ymd`: infer it from the clock strings.
        guard let ymd = n.ymd else { return nil }
        guard let s = n.start, let e = n.end, e < s else { return ymd }
        let p = ymd.split(separator: "-").compactMap { Int($0) }
        guard p.count == 3 else { return ymd }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        var comps = DateComponents(); comps.year = p[0]; comps.month = p[1]; comps.day = p[2]
        guard let base = cal.date(from: comps),
              let next = cal.date(byAdding: .day, value: 1, to: base) else { return ymd }
        let o = cal.dateComponents([.year, .month, .day], from: next)
        return String(format: "%04d-%02d-%02d", o.year ?? 0, o.month ?? 0, o.day ?? 0)
    }

    // every date with a night (by wake date), activity, or daytime stress — newest first;
    // the unit both the home hero and AllDaysView iterate.
    var days: [String] {
        var set = Set(activity_profile.keys)
        if let stress { set.formUnion(stress.daily.keys) }
        for n in nights { if let w = wakeYmd(n) { set.insert(w) } }
        return set.sorted(by: >)
    }

    // the primary sleep you woke from on the morning of `day` — the longest in-bed night
    // wins over same-morning naps. Falls back to a MM-DD match for older data lacking ymd.
    func night(forDay day: String) -> NightRow? {
        let cands = nights.filter { wakeYmd($0) == day }
        if let best = cands.max(by: { ($0.in_bed_h ?? 0) < ($1.in_bed_h ?? 0) }) { return best }
        return nights.first { $0.ymd == nil && ($0.date ?? "").hasSuffix(String(day.suffix(5))) }
    }

    /// One value per wake-date (longest night wins), oldest first — feeds vital trend charts.
    func nightlySeries(_ pick: (NightRow) -> Double?) -> [DatedVital] {
        var byDay: [String: (dur: Double, value: Double)] = [:]
        for night in nights {
            guard let value = pick(night), value.isFinite else { continue }
            guard let day = wakeYmd(night) ?? night.ymd else { continue }
            let dur = night.in_bed_h ?? 0
            if byDay[day] == nil || dur > byDay[day]!.dur {
                byDay[day] = (dur, value)
            }
        }
        return byDay.keys.sorted().map { DatedVital(date: $0, value: byDay[$0]!.value) }
    }
}

struct DatedVital: Identifiable {
    let date: String
    let value: Double
    var id: String { date }
}

enum VitalKind: String, Identifiable, CaseIterable {
    case hrv, heartRate, temp, oxygen
    var id: String { rawValue }
    var title: String {
        switch self {
        case .hrv: return "Nightly HRV"
        case .heartRate: return "Heart rate"
        case .temp: return "Skin temperature"
        case .oxygen: return "Blood O₂"
        }
    }
    func unit(_ units: UnitSystem) -> String {
        switch self {
        case .hrv: return "ms"
        case .heartRate: return "bpm"
        case .temp: return units.temperatureUnit
        case .oxygen: return "%"
        }
    }
    var caption: String {
        switch self {
        case .hrv: return "RMSSD from the longest sleep of each morning"
        case .heartRate: return "Hour by hour from the beats the ring recorded, plus the nightly minimum resting rate"
        case .temp: return "Nightly skin temperature"
        case .oxygen: return "Nightly average blood oxygen"
        }
    }
    var decimals: Int {
        switch self { case .temp: return 1; default: return 0 }
    }
    func series(in s: Summary, units: UnitSystem) -> [DatedVital] {
        switch self {
        case .hrv: return s.nightlySeries(\.hrv_ms)
        case .heartRate: return s.nightlySeries(\.rhr)
        case .temp:
            return s.nightlySeries(\.skin_temp).map { DatedVital(date: $0.date, value: units.temperature($0.value)) }
        case .oxygen: return s.nightlySeries(\.spo2_mean)
        }
    }
    func baseline(in s: Summary) -> Double? {
        switch self {
        case .hrv: return s.vitals.hrv.baseline
        case .heartRate: return s.vitals.rhr.baseline
        default: return nil
        }
    }
    var goodWhenPositive: Bool {
        switch self {
        case .hrv, .oxygen: return true
        case .heartRate, .temp: return false
        }
    }
}

// selects which day + which tab the full-page report opens on.
struct ReportSel: Identifiable, Hashable { let day: String; let sleep: Bool; var id: String { day + (sleep ? "-s" : "-a") } }

// A calendar-day activity profile is convenient for storage, but people experience
// activity between waking and going back to bed. This view model joins the tail of
// the selected day to the next day's post-midnight buckets when necessary.
struct TimedActivityPoint: Identifiable {
    let hour: Double       // hours since the selected day's midnight; may exceed 24
    let met: Double
    var id: Double { hour }
}

struct WakingActivityTimeline {
    let startHour: Double
    let endHour: Double
    let nowHour: Double?
    let points: [TimedActivityPoint]
    let startCaption: String
    let endCaption: String
}

extension WakingActivityTimeline {
    struct ScrubReading: Equatable {
        let hour: Double
        let clock: String
        let met: Double?
    }

    /// Map a normalized horizontal chart position (`0...1`) to its exact clock time
    /// and nearest activity bucket's MET value when covered by recorded buckets.
    func reading(atFraction fraction: Double) -> ScrubReading {
        let f = min(1, max(0, fraction.isFinite ? fraction : 0))
        let span = max(1, endHour - startHour)
        let hour = startHour + f * span
        let clock = clockLabel(hour)
        let met: Double? = {
            guard !points.isEmpty else { return nil }
            if let nowHour, hour > nowHour + 1e-9 { return nil }
            let bucket: Double
            if points.count >= 2 {
                bucket = zip(points, points.dropFirst())
                    .map { $1.hour - $0.hour }
                    .filter { $0 > 1e-6 }
                    .min() ?? 0.25
            } else {
                bucket = 0.25
            }
            var nearest = points[0]
            var bestDist = abs(nearest.hour - hour)
            for point in points.dropFirst() {
                let dist = abs(point.hour - hour)
                if dist < bestDist - 1e-9 || (abs(dist - bestDist) <= 1e-9 && point.hour > nearest.hour) {
                    nearest = point
                    bestDist = dist
                }
            }
            guard bestDist <= bucket * 0.75 + 1e-6 else { return nil }
            return nearest.met
        }()
        return ScrubReading(hour: hour, clock: clock, met: met)
    }
}

extension Summary {
    static func dayNowFraction(for day: String, now: Date = Date(), calendar: Calendar = .current) -> Double? {
        guard day == localDay(now, calendar: calendar) else { return nil }
        let c = calendar.dateComponents([.hour, .minute], from: now)
        let minutes = Double(c.hour ?? 0) * 60 + Double(c.minute ?? 0)
        return min(1, max(0, minutes / (24 * 60)))
    }

    func wakingActivityTimeline(for day: String, now: Date = Date(), calendar: Calendar = .current) -> WakingActivityTimeline {
        let recentMainSleeps = Array(nights.filter { ($0.in_bed_h ?? 0) >= 3 }.prefix(14))
        let wake = night(forDay: day)?.end.flatMap(clockHour)
            ?? median(recentMainSleeps.compactMap { $0.end.flatMap(clockHour) })
            ?? 6

        // Prefer the sleep that actually started after this waking day. On a current
        // day it does not exist yet, so use the recent median main-sleep onset.
        let sameDaySleeps = nights.filter { $0.ymd == day && ($0.in_bed_h ?? 0) >= 3 }
        let observedBed = sameDaySleeps.max { ($0.in_bed_h ?? 0) < ($1.in_bed_h ?? 0) }?
            .start.flatMap(clockHour).map { hourAfterWake($0, wake: wake) }
        let estimatedBed = median(recentMainSleeps.compactMap { n -> Double? in
            guard let start = n.start.flatMap(clockHour) else { return nil }
            return start < 12 ? start + 24 : start
        }) ?? 23

        let today = localDay(now, calendar: calendar)
        let c = calendar.dateComponents([.hour, .minute], from: now)
        let clockNow = Double(c.hour ?? 0) + Double(c.minute ?? 0) / 60
        let sameDayNow: Double? = day == today ? clockNow : nil
        let bed = observedBed ?? hourAfterWake(estimatedBed, wake: wake)
        let end = min(30, max(wake + 4, bed, sameDayNow ?? 0))
        let endIsNow = sameDayNow.map { $0 > bed } ?? false
        let candidateNow: Double? = if let sameDayNow {
            sameDayNow
        } else if observedBed == nil && nextDay(after: day, calendar: calendar) == today {
            24 + clockNow
        } else {
            nil
        }
        let markerNowHour = candidateNow.flatMap { ($0 >= wake && $0 <= end) ? $0 : nil }

        let profiles: [(offset: Double, values: [Double])] = [
            (0, activity_profile[day] ?? []),
            (24, nextDay(after: day, calendar: calendar).flatMap { activity_profile[$0] } ?? []),
        ]
        var points: [TimedActivityPoint] = []
        for profile in profiles where profile.values.count > 1 {
            let bucket = 24 / Double(profile.values.count)
            for (index, value) in profile.values.enumerated() {
                let hour = profile.offset + (Double(index) + 0.5) * bucket
                if hour >= wake - bucket && hour <= end + bucket {
                    points.append(TimedActivityPoint(hour: hour, met: value))
                }
            }
        }

        return WakingActivityTimeline(
            startHour: wake,
            endHour: end,
            nowHour: markerNowHour,
            points: points,
            startCaption: "wake \(clockLabel(wake))",
            endCaption: endIsNow
                ? "now \(clockLabel(end))"
                : "\(observedBed == nil ? "estimated bed" : "bed") \(clockLabel(end))"
        )
    }
}

private func clockHour(_ value: String) -> Double? {
    let parts = value.split(separator: ":").compactMap { Double($0) }
    guard parts.count >= 2, (0..<24).contains(parts[0]), (0..<60).contains(parts[1]) else { return nil }
    return parts[0] + parts[1] / 60
}

private func hourAfterWake(_ hour: Double, wake: Double) -> Double {
    var result = hour
    while result <= wake { result += 24 }
    return result
}

private func median(_ values: [Double]) -> Double? {
    guard !values.isEmpty else { return nil }
    let sorted = values.sorted()
    let middle = sorted.count / 2
    return sorted.count.isMultiple(of: 2)
        ? (sorted[middle - 1] + sorted[middle]) / 2
        : sorted[middle]
}

private func localDay(_ date: Date, calendar: Calendar = .current) -> String {
    let c = calendar.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
}

private func nextDay(after day: String, calendar: Calendar = .current) -> String? {
    let parts = day.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 3 else { return nil }
    var gregorian = Calendar(identifier: .gregorian)
    gregorian.timeZone = calendar.timeZone
    var c = DateComponents(); c.year = parts[0]; c.month = parts[1]; c.day = parts[2]
    guard let date = gregorian.date(from: c), let next = gregorian.date(byAdding: .day, value: 1, to: date) else { return nil }
    let n = gregorian.dateComponents([.year, .month, .day], from: next)
    return String(format: "%04d-%02d-%02d", n.year ?? 0, n.month ?? 0, n.day ?? 0)
}

private func clockLabel(_ hour: Double) -> String {
    let totalMinutes = ((Int((hour * 60).rounded()) % 1440) + 1440) % 1440
    return String(format: "%02d:%02d", totalMinutes / 60, totalMinutes % 60)
}

/// Persists manual bedtime and wake-up adjustments in `bedtime_overrides.json` beside
/// `oura.db` so `oura-summary` (FFI) reads the exact same format on iOS and desktop.
enum BedtimeOverrideStore {
    struct Entry: Codable, Equatable {
        var start_ds: Int64
        var end_ds: Int64
        var start: String? = nil
        var end: String? = nil
    }

    static func fileURL(for dbPath: String? = nil) -> URL {
        let path = dbPath ?? DB.readPath()
        let dir = URL(fileURLWithPath: path).deletingLastPathComponent()
        return dir.appendingPathComponent("bedtime_overrides.json")
    }

    static func load(dbPath: String? = nil) -> [String: Entry] {
        let url = fileURL(for: dbPath)
        guard let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([String: Entry].self, from: data) else {
            return [:]
        }
        return entries
    }

    private static func write(_ map: [String: Entry], dbPath: String? = nil) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(map)
        let primary = fileURL(for: dbPath)
        try data.write(to: primary, options: .atomic)
        if dbPath == nil {
            let writable = DB.url.deletingLastPathComponent().appendingPathComponent("bedtime_overrides.json")
            if writable != primary {
                try? data.write(to: writable, options: .atomic)
            }
        }
    }

    private static func hmMinutes(_ hm: String?) -> Int {
        let parts = (hm ?? "00:00").split(separator: ":").compactMap { Int($0) }
        return (parts.first ?? 0) * 60 + (parts.count > 1 ? parts[1] : 0)
    }

    static func set(startHM: String, endHM: String, forNightKey key: String, night: NightRow? = nil, dbPath: String? = nil) throws {
        var map = load(dbPath: dbPath)
        let baseStartDs = night?.raw_start_ds ?? night?.start_ds ?? 10_000
        let baseStartMin = hmMinutes(night?.raw_start ?? night?.start ?? "00:00")
        let newStartMin = hmMinutes(startHM)
        let newEndMin = hmMinutes(endHM)
        var deltaStartMin = (newStartMin - baseStartMin) % 1440
        if deltaStartMin > 720 { deltaStartMin -= 1440 }
        if deltaStartMin < -720 { deltaStartMin += 1440 }
        let spanMin = newEndMin > newStartMin ? (newEndMin - newStartMin) : (newEndMin + 1440 - newStartMin)
        let startDs = baseStartDs + Int64(deltaStartMin) * 600
        let endDs = startDs + Int64(max(30, min(1200, spanMin))) * 600
        let entry = Entry(start_ds: startDs, end_ds: endDs, start: startHM, end: endHM)
        map[key] = entry
        if let rawStart = night?.raw_start_ds ?? night?.start_ds {
            map["\(rawStart)"] = entry
            if let cu = night?.captured_unix {
                map["\(rawStart):\(cu)"] = entry
            }
        }
        try write(map, dbPath: dbPath)
    }

    static func clear(forNightKey key: String, night: NightRow? = nil, dbPath: String? = nil) throws {
        var map = load(dbPath: dbPath)
        map.removeValue(forKey: key)
        if let rawStart = night?.raw_start_ds ?? night?.start_ds {
            map.removeValue(forKey: "\(rawStart)")
            if let cu = night?.captured_unix {
                map.removeValue(forKey: "\(rawStart):\(cu)")
            }
        }
        try write(map, dbPath: dbPath)
    }
}
