import Foundation

/// The app-wide metric/imperial preference (set in the profile sheet). Everything is
/// stored in SI — meters, °C, cm, kg — and converted only for display, so switching
/// never rewrites data. Views read it with
/// `@AppStorage(UnitSystem.storageKey) var units: UnitSystem = .deviceDefault`
/// so they re-render the moment it changes.
enum UnitSystem: String, CaseIterable, Identifiable {
    case metric, imperial

    static let storageKey = "unitSystem"

    /// Until the user picks, follow the device region (US → imperial).
    static var deviceDefault: UnitSystem {
        Locale.current.measurementSystem == .us ? .imperial : .metric
    }

    /// For non-view code (formatters) that can't hold an `@AppStorage`.
    static var current: UnitSystem {
        UserDefaults.standard.string(forKey: storageKey).flatMap(UnitSystem.init(rawValue:)) ?? deviceDefault
    }

    var id: String { rawValue }
    var label: String { self == .metric ? "Metric" : "Imperial" }
    var isMetric: Bool { self == .metric }

    // MARK: Distance (runs, daily distance)

    static let metersPerMile = 1609.344
    var distanceUnit: String { isMetric ? "km" : "mi" }
    var metersPerDistanceUnit: Double { isMetric ? 1000 : Self.metersPerMile }
    func distance(_ meters: Double) -> Double { meters / metersPerDistanceUnit }

    // MARK: Short lengths (elevation, open-water swims)

    static let metersPerFoot = 0.3048
    static let metersPerYard = 0.9144
    var elevationUnit: String { isMetric ? "m" : "ft" }
    func elevation(_ meters: Double) -> Double { isMetric ? meters : meters / Self.metersPerFoot }
    func formatElevation(_ meters: Double) -> String {
        "\(Int(elevation(meters).rounded())) \(elevationUnit)"
    }

    // MARK: Temperature

    var temperatureUnit: String { isMetric ? "°C" : "°F" }
    func temperature(_ celsius: Double) -> Double { isMetric ? celsius : celsius * 9 / 5 + 32 }
    /// A temperature *difference* (deviation from baseline): scale only, no offset.
    func temperatureDelta(_ celsius: Double) -> Double { isMetric ? celsius : celsius * 9 / 5 }

    // MARK: Body (profile)

    static let kgPerPound = 0.45359237
    static let cmPerInch = 2.54
}
