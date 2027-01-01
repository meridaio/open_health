import Foundation
import Combine
import UserNotifications

struct NotificationPreferences: Equatable {
    var lowBatteryEnabled: Bool = false
    var lowBatteryThreshold: Int = 20
    var windDownEnabled: Bool = false
    var windDownOffsetMinutes: Int = 30
    var windDownUseCustomTime: Bool = false
    var windDownCustomMinutes: Int = 22 * 60
    var symptomAlertEnabled: Bool = false

    static let batteryThresholdChoices: [Int] = [15, 20, 25]
    static let windDownOffsetChoices: [Int] = [30, 60]
}

struct NotificationScheduleState: Equatable {
    var lastLowBatteryNotifiedDay: String? = nil
    var lastSymptomNotifiedDay: String? = nil
}

enum NotificationAction: Equatable {
    case scheduleLowBattery(fireDate: Date, batteryPct: Int, threshold: Int)
    case cancelLowBattery(clearDedup: Bool)
    case scheduleWindDown(hour: Int, minute: Int)
    case cancelWindDown
    case fireSymptomAlert(trafficLight: String, day: String)
}

/// Pure, deterministic notification planning logic kept free of `UNUserNotificationCenter`
/// so thresholds, bedtime derivation, cancellation, and daily deduplication are unit-testable.
enum NotificationPlanner {
    static let fallbackAlertMinutes = 21 * 60           // 21:00
    static let fallbackBedtimeMinutes = 22 * 60 + 30    // 22:30 (alert 90m prior = 21:00)
    static let lowBatteryLeadMinutes = 90

    static func localDayString(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    static func parseClockMinutes(_ value: String) -> Int? {
        let parts = value.split(separator: ":").compactMap { Int($0) }
        guard parts.count >= 2, (0..<24).contains(parts[0]), (0..<60).contains(parts[1]) else {
            return nil
        }
        return parts[0] * 60 + parts[1]
    }

    static func normalizeMinutes(_ minutes: Int) -> Int {
        ((minutes % 1440) + 1440) % 1440
    }

    /// Median sleep onset (minutes since midnight) across up to 14 recent main sleeps
    /// (`in_bed_h >= 3`). Shifts post-midnight starts (`< 12:00`) past 24:00 so `23:30`
    /// and `00:30` average to `00:00` rather than noon.
    static func typicalBedtimeMinutes(from nights: [NightRow]) -> Int? {
        let onsets = nights
            .filter { ($0.in_bed_h ?? 0) >= 3 }
            .prefix(14)
            .compactMap { night -> Int? in
                guard let start = night.start, let mins = parseClockMinutes(start) else { return nil }
                return mins < 12 * 60 ? mins + 1440 : mins
            }
            .sorted()

        guard !onsets.isEmpty else { return nil }
        let mid = onsets.count / 2
        let medianMins = onsets.count.isMultiple(of: 2)
            ? (onsets[mid - 1] + onsets[mid]) / 2
            : onsets[mid]
        return normalizeMinutes(medianMins)
    }

    /// Target fire date for the pre-bedtime low battery alert (90 minutes before
    /// typical bedtime, falling back to 21:00). If already inside the 90-minute
    /// pre-bedtime window, schedules 60 seconds from `now`; if past bedtime, returns `nil`.
    static func lowBatteryFireDate(
        typicalBedtimeMinutes: Int?,
        now: Date,
        calendar: Calendar = .current
    ) -> Date? {
        let startOfDay = calendar.startOfDay(for: now)
        let effectiveBedtime: Int
        let effectiveAlert: Int
        if let bedtime = typicalBedtimeMinutes {
            effectiveBedtime = bedtime < 12 * 60 ? bedtime + 1440 : bedtime
            effectiveAlert = effectiveBedtime - lowBatteryLeadMinutes
        } else {
            effectiveBedtime = fallbackBedtimeMinutes
            effectiveAlert = fallbackAlertMinutes
        }

        guard let alertDate = calendar.date(byAdding: .minute, value: effectiveAlert, to: startOfDay),
              let bedtimeDate = calendar.date(byAdding: .minute, value: effectiveBedtime, to: startOfDay) else {
            return nil
        }

        if now < alertDate {
            return alertDate
        }
        if now < bedtimeDate {
            return now.addingTimeInterval(60)
        }
        return nil
    }

    static func windDownTime(
        preferences: NotificationPreferences,
        typicalBedtimeMinutes: Int?
    ) -> (hour: Int, minute: Int) {
        if preferences.windDownUseCustomTime {
            let mins = normalizeMinutes(preferences.windDownCustomMinutes)
            return (mins / 60, mins % 60)
        }
        let base = typicalBedtimeMinutes ?? fallbackBedtimeMinutes
        let target = normalizeMinutes(base - preferences.windDownOffsetMinutes)
        return (target / 60, target % 60)
    }

    static func plan(
        summary: Summary?,
        preferences: NotificationPreferences,
        state: NotificationScheduleState,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [NotificationAction] {
        var actions: [NotificationAction] = []
        let today = localDayString(now, calendar: calendar)
        let typicalBedtime = summary.flatMap { typicalBedtimeMinutes(from: $0.nights) }

        // 1. Pre-bedtime low battery alert
        if !preferences.lowBatteryEnabled {
            actions.append(.cancelLowBattery(clearDedup: false))
        } else if let batteryPct = summary?.device?.battery_pct {
            if batteryPct > preferences.lowBatteryThreshold {
                actions.append(.cancelLowBattery(clearDedup: true))
            } else if state.lastLowBatteryNotifiedDay != today,
                      let fireDate = lowBatteryFireDate(
                        typicalBedtimeMinutes: typicalBedtime,
                        now: now,
                        calendar: calendar
                      ) {
                actions.append(.scheduleLowBattery(
                    fireDate: fireDate,
                    batteryPct: batteryPct,
                    threshold: preferences.lowBatteryThreshold
                ))
            }
        }

        // 2. Bedtime wind-down reminder
        if preferences.windDownEnabled {
            let time = windDownTime(preferences: preferences, typicalBedtimeMinutes: typicalBedtime)
            actions.append(.scheduleWindDown(hour: time.hour, minute: time.minute))
        } else {
            actions.append(.cancelWindDown)
        }

        // 3. Symptom Radar morning alert (only for today's reading so stale nights never re-alert)
        if preferences.symptomAlertEnabled,
           let radar = summary?.symptoms,
           radar.available,
           radar.trafficLight != "NO_SIGNS" {
            let alertDay = radar.date.isEmpty ? today : radar.date
            if alertDay == today, state.lastSymptomNotifiedDay != alertDay {
                actions.append(.fireSymptomAlert(trafficLight: radar.trafficLight, day: alertDay))
            }
        }

        return actions
    }
}

/// Manages opt-in local notifications for ring battery, bedtime wind-down,
/// and Symptom Radar signs. All alerts are disabled by default.
final class NotificationManager: ObservableObject {
    static let shared = NotificationManager()

    private static let lowBatteryID = "io.merida.openoura.low-battery"
    private static let windDownID = "io.merida.openoura.wind-down"
    private static let symptomID = "io.merida.openoura.symptom-radar"

    private static let lowBatteryEnabledKey = "openoura.notif.lowBattery.enabled"
    private static let lowBatteryThresholdKey = "openoura.notif.lowBattery.threshold"
    private static let lowBatteryLastDayKey = "openoura.notif.lowBattery.lastNotifiedDay"

    private static let windDownEnabledKey = "openoura.notif.windDown.enabled"
    private static let windDownOffsetKey = "openoura.notif.windDown.offsetMinutes"
    private static let windDownUseCustomKey = "openoura.notif.windDown.useCustomTime"
    private static let windDownCustomMinutesKey = "openoura.notif.windDown.customMinutes"

    private static let symptomEnabledKey = "openoura.notif.symptom.enabled"
    private static let symptomLastDayKey = "openoura.notif.symptom.lastNotifiedDay"

    private let defaults: UserDefaults

    @Published private(set) var lowBatteryEnabled: Bool
    @Published private(set) var lowBatteryThreshold: Int
    @Published private(set) var windDownEnabled: Bool
    @Published private(set) var windDownOffsetMinutes: Int
    @Published private(set) var windDownUseCustomTime: Bool
    @Published private(set) var windDownCustomMinutes: Int
    @Published private(set) var symptomAlertEnabled: Bool
    @Published var status: String = ""

    private var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.lowBatteryEnabled = defaults.bool(forKey: Self.lowBatteryEnabledKey)
        let savedThreshold = defaults.integer(forKey: Self.lowBatteryThresholdKey)
        self.lowBatteryThreshold = NotificationPreferences.batteryThresholdChoices.contains(savedThreshold)
            ? savedThreshold
            : 20
        self.windDownEnabled = defaults.bool(forKey: Self.windDownEnabledKey)
        let savedOffset = defaults.integer(forKey: Self.windDownOffsetKey)
        self.windDownOffsetMinutes = NotificationPreferences.windDownOffsetChoices.contains(savedOffset)
            ? savedOffset
            : 30
        self.windDownUseCustomTime = defaults.bool(forKey: Self.windDownUseCustomKey)
        if defaults.object(forKey: Self.windDownCustomMinutesKey) != nil {
            self.windDownCustomMinutes = NotificationPlanner.normalizeMinutes(
                defaults.integer(forKey: Self.windDownCustomMinutesKey)
            )
        } else {
            self.windDownCustomMinutes = 22 * 60
        }
        self.symptomAlertEnabled = defaults.bool(forKey: Self.symptomEnabledKey)
    }

    var preferences: NotificationPreferences {
        NotificationPreferences(
            lowBatteryEnabled: lowBatteryEnabled,
            lowBatteryThreshold: lowBatteryThreshold,
            windDownEnabled: windDownEnabled,
            windDownOffsetMinutes: windDownOffsetMinutes,
            windDownUseCustomTime: windDownUseCustomTime,
            windDownCustomMinutes: windDownCustomMinutes,
            symptomAlertEnabled: symptomAlertEnabled
        )
    }

    var scheduleState: NotificationScheduleState {
        NotificationScheduleState(
            lastLowBatteryNotifiedDay: defaults.string(forKey: Self.lowBatteryLastDayKey),
            lastSymptomNotifiedDay: defaults.string(forKey: Self.symptomLastDayKey)
        )
    }

    func setLowBatteryEnabled(_ enabled: Bool, summary: Summary?) {
        lowBatteryEnabled = enabled
        defaults.set(enabled, forKey: Self.lowBatteryEnabledKey)
        if enabled {
            requestAuthorizationAndEvaluate(summary: summary)
        } else {
            evaluate(summary: summary)
        }
    }

    func setLowBatteryThreshold(_ threshold: Int, summary: Summary?) {
        let clamped = NotificationPreferences.batteryThresholdChoices.contains(threshold) ? threshold : 20
        lowBatteryThreshold = clamped
        defaults.set(clamped, forKey: Self.lowBatteryThresholdKey)
        defaults.removeObject(forKey: Self.lowBatteryLastDayKey)
        evaluate(summary: summary)
    }

    func setWindDownEnabled(_ enabled: Bool, summary: Summary?) {
        windDownEnabled = enabled
        defaults.set(enabled, forKey: Self.windDownEnabledKey)
        if enabled {
            requestAuthorizationAndEvaluate(summary: summary)
        } else {
            evaluate(summary: summary)
        }
    }

    func setWindDownOffsetMinutes(_ offset: Int, summary: Summary?) {
        let clamped = NotificationPreferences.windDownOffsetChoices.contains(offset) ? offset : 30
        windDownUseCustomTime = false
        windDownOffsetMinutes = clamped
        defaults.set(false, forKey: Self.windDownUseCustomKey)
        defaults.set(clamped, forKey: Self.windDownOffsetKey)
        evaluate(summary: summary)
    }

    func setWindDownUseCustomTime(_ useCustom: Bool, summary: Summary?) {
        windDownUseCustomTime = useCustom
        defaults.set(useCustom, forKey: Self.windDownUseCustomKey)
        evaluate(summary: summary)
    }

    func setWindDownCustomMinutes(_ minutes: Int, summary: Summary?) {
        let normalized = NotificationPlanner.normalizeMinutes(minutes)
        windDownCustomMinutes = normalized
        windDownUseCustomTime = true
        defaults.set(true, forKey: Self.windDownUseCustomKey)
        defaults.set(normalized, forKey: Self.windDownCustomMinutesKey)
        evaluate(summary: summary)
    }

    func setSymptomAlertEnabled(_ enabled: Bool, summary: Summary?) {
        symptomAlertEnabled = enabled
        defaults.set(enabled, forKey: Self.symptomEnabledKey)
        if enabled {
            requestAuthorizationAndEvaluate(summary: summary)
        }
    }

    func requestAuthorizationAndEvaluate(summary: Summary?) {
        guard !isRunningTests else { return }
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { [weak self] granted, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let error {
                    self.status = "Notification permission error: \(error.localizedDescription)"
                    return
                }
                guard granted else {
                    self.status = "Notifications are off in iOS Settings."
                    return
                }
                self.status = ""
                self.evaluate(summary: summary)
            }
        }
    }

    func evaluate(summary: Summary?, now: Date = Date(), calendar: Calendar = .current) {
        guard !isRunningTests else { return }
        guard summary?.error == nil else { return }

        let actions = NotificationPlanner.plan(
            summary: summary,
            preferences: preferences,
            state: scheduleState,
            now: now,
            calendar: calendar
        )
        let center = UNUserNotificationCenter.current()
        let today = NotificationPlanner.localDayString(now, calendar: calendar)

        for action in actions {
            switch action {
            case .cancelLowBattery(let clearDedup):
                center.removePendingNotificationRequests(withIdentifiers: [Self.lowBatteryID])
                if clearDedup {
                    defaults.removeObject(forKey: Self.lowBatteryLastDayKey)
                }

            case .scheduleLowBattery(let fireDate, let batteryPct, _):
                let content = UNMutableNotificationContent()
                content.title = "Ring battery at \(batteryPct)%"
                content.body = "Charge your ring before bed so tonight's sleep tracks cleanly."
                content.sound = .default
                let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: fireDate)
                let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
                let request = UNNotificationRequest(identifier: Self.lowBatteryID, content: content, trigger: trigger)
                let previousDay = defaults.string(forKey: Self.lowBatteryLastDayKey)
                defaults.set(today, forKey: Self.lowBatteryLastDayKey)
                center.add(request) { [weak self] error in
                    guard let self else { return }
                    if let error {
                        dlog("notif", "low battery schedule failed: \(error.localizedDescription)")
                        if let previousDay {
                            self.defaults.set(previousDay, forKey: Self.lowBatteryLastDayKey)
                        } else {
                            self.defaults.removeObject(forKey: Self.lowBatteryLastDayKey)
                        }
                    }
                }

            case .cancelWindDown:
                center.removePendingNotificationRequests(withIdentifiers: [Self.windDownID])

            case .scheduleWindDown(let hour, let minute):
                let content = UNMutableNotificationContent()
                content.title = "Time to wind down"
                content.body = "Ease into your evening routine ahead of bedtime."
                content.sound = .default
                var comps = DateComponents()
                comps.hour = hour
                comps.minute = minute
                let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: true)
                let request = UNNotificationRequest(identifier: Self.windDownID, content: content, trigger: trigger)
                center.add(request) { error in
                    if let error {
                        dlog("notif", "wind-down schedule failed: \(error.localizedDescription)")
                    }
                }

            case .fireSymptomAlert(let trafficLight, let day):
                let content = UNMutableNotificationContent()
                if trafficLight == "MAJOR_SIGNS" {
                    content.title = "Major signs in Symptom Radar"
                    content.body = "Several overnight signals shifted from your baseline. Check Readiness and consider extra rest."
                } else {
                    content.title = "Minor signs in Symptom Radar"
                    content.body = "One or more overnight signals shifted slightly from your baseline. Take a look in Tracen."
                }
                content.sound = .default
                let request = UNNotificationRequest(identifier: Self.symptomID, content: content, trigger: nil)
                let previousDay = defaults.string(forKey: Self.symptomLastDayKey)
                defaults.set(day, forKey: Self.symptomLastDayKey)
                center.add(request) { [weak self] error in
                    guard let self else { return }
                    if let error {
                        dlog("notif", "symptom alert failed: \(error.localizedDescription)")
                        if let previousDay {
                            self.defaults.set(previousDay, forKey: Self.symptomLastDayKey)
                        } else {
                            self.defaults.removeObject(forKey: Self.symptomLastDayKey)
                        }
                    }
                }
            }
        }
    }
}
