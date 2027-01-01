import Foundation
import ActivityKit

/// Shared ActivityKit attributes for an in-progress outdoor or indoor run.
/// Compiled into both `OuraApp` and `TracenWidgets`.
struct RunActivityAttributes: ActivityAttributes, Sendable {
    struct ContentState: Codable, Hashable, Sendable {
        var elapsedSec: Double
        var distanceMeters: Double
        var currentPaceSecPerKm: Double?
        var avgPaceSecPerKm: Double?
        var splitCount: Int
        var isPaused: Bool
        /// Wall-clock anchor date (`measuredAt - elapsedSec`) captured when `elapsedSec`
        /// was recorded so `Text(_:style: .timer)` never jumps backwards on Lock Screen redraws.
        var timerAnchorDate: Date

        init(
            elapsedSec: Double,
            distanceMeters: Double,
            currentPaceSecPerKm: Double?,
            avgPaceSecPerKm: Double?,
            splitCount: Int,
            isPaused: Bool,
            timerAnchorDate: Date? = nil,
            measuredAt: Date = Date()
        ) {
            self.elapsedSec = elapsedSec
            self.distanceMeters = distanceMeters
            self.currentPaceSecPerKm = currentPaceSecPerKm
            self.avgPaceSecPerKm = avgPaceSecPerKm
            self.splitCount = splitCount
            self.isPaused = isPaused
            let safeElapsed = elapsedSec.isFinite ? max(0, elapsedSec) : 0
            self.timerAnchorDate = timerAnchorDate ?? measuredAt.addingTimeInterval(-safeElapsed)
        }

        var formattedElapsed: String {
            guard elapsedSec.isFinite else { return "00:00" }
            let clamped = max(0, min(elapsedSec, 359_999))
            let total = Int(clamped.rounded())
            let h = total / 3600
            let m = (total % 3600) / 60
            let s = total % 60
            return h > 0
                ? String(format: "%d:%02d:%02d", h, m, s)
                : String(format: "%02d:%02d", m, s)
        }

        func distanceUnit(isImperial: Bool) -> String {
            isImperial ? "mi" : "km"
        }

        func formattedDistance(isImperial: Bool) -> String {
            guard distanceMeters.isFinite else { return "0.00" }
            let divisor = isImperial ? 1609.344 : 1000.0
            return String(format: "%.2f", max(0, distanceMeters) / divisor)
        }

        func formattedDistanceWithUnit(isImperial: Bool) -> String {
            "\(formattedDistance(isImperial: isImperial)) \(distanceUnit(isImperial: isImperial))"
        }

        func formattedCompactDistance(isImperial: Bool) -> String {
            guard distanceMeters.isFinite else { return "0.0" }
            let divisor = isImperial ? 1609.344 : 1000.0
            return String(format: "%.1f %@", max(0, distanceMeters) / divisor, distanceUnit(isImperial: isImperial))
        }

        /// Matches `WorkoutStore.formattedPace` truncation so Live Activity and
        /// saved workout summaries display identical pace strings.
        func formattedPace(_ secPerKm: Double?, isImperial: Bool) -> String {
            guard let secPerKm, secPerKm.isFinite, secPerKm > 0 else { return "–:––" }
            let factor = isImperial ? 1.609344 : 1.0
            let scaled = secPerKm * factor
            guard scaled.isFinite, scaled > 0, scaled < 36000 else { return "–:––" }
            let totalSeconds = Int(scaled)
            guard totalSeconds > 0 else { return "–:––" }
            return String(format: "%d:%02d", totalSeconds / 60, totalSeconds % 60)
        }

        func formattedPaceWithUnit(_ secPerKm: Double?, isImperial: Bool) -> String {
            "\(formattedPace(secPerKm, isImperial: isImperial)) /\(distanceUnit(isImperial: isImperial))"
        }
    }

    var isIndoor: Bool
    var unitSystemRaw: String
    var startedAt: Date

    var isImperial: Bool { unitSystemRaw == "imperial" }
}
