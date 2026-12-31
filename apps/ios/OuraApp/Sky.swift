import SwiftUI
import Combine
import CoreLocation

/// Whether the app shows its day or night look: day from sunrise to sunset where you are.
///
/// The place comes from iOS's last known location, and only once location access has been
/// granted for recording runs; this never asks for it. The coordinate is rounded to about
/// 11 km, kept on this iPhone, and good enough to put sunrise within a minute.
/// Without a place, day is 7:00 to 19:00.
@MainActor
final class Sky: ObservableObject {
    static let shared = Sky()

    @Published private(set) var isDay = true
    private let locations = CLLocationManager()
    private var clock: AnyCancellable?

    private init() {
        clock = NowClock.shared.$now.sink { [weak self] now in
            MainActor.assumeIsolated { self?.update(now) }
        }
    }

    private func update(_ now: Date) {
        let day = Self.launchOverride ?? Self.isDaytime(now, place: place())
        if day != isDay { isDay = day }
    }

    /// QA hook: `simctl launch … -sky day` or `-sky night`.
    private static let launchOverride: Bool? = {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "-sky"), index + 1 < args.count else { return nil }
        return args[index + 1] == "day"
    }()

    private static let placeKey = "sky.place"

    private func place() -> CLLocationCoordinate2D? {
        let defaults = UserDefaults.standard
        if [.authorizedWhenInUse, .authorizedAlways].contains(locations.authorizationStatus),
           let here = locations.location?.coordinate {
            let rounded = [here.latitude, here.longitude].map { ($0 * 10).rounded() / 10 }
            if defaults.array(forKey: Self.placeKey) as? [Double] != rounded {
                defaults.set(rounded, forKey: Self.placeKey)
            }
        }
        guard let saved = defaults.array(forKey: Self.placeKey) as? [Double], saved.count == 2 else { return nil }
        return CLLocationCoordinate2D(latitude: saved[0], longitude: saved[1])
    }

    nonisolated static func isDaytime(_ date: Date, place: CLLocationCoordinate2D?,
                                      calendar: Calendar = .current) -> Bool {
        guard let place else { return (7..<19).contains(calendar.component(.hour, from: date)) }
        // -0.833° is the usual sunrise and sunset: the sun's upper edge, bent by the air.
        return sunAltitude(date, latitude: place.latitude, longitude: place.longitude) > -0.833
    }

    /// Degrees above the horizon, by the Astronomical Almanac's low-precision formula.
    nonisolated static func sunAltitude(_ date: Date, latitude: Double, longitude: Double) -> Double {
        let rad = Double.pi / 180
        let days = (date.timeIntervalSince1970 - 946_728_000) / 86_400 // since noon UTC, 1 Jan 2000
        let anomaly = (357.529 + 0.98560028 * days) * rad
        let ecliptic = (280.459 + 0.98564736 * days + 1.915 * sin(anomaly) + 0.020 * sin(2 * anomaly)) * rad
        let tilt = 23.439 * rad
        let ascension = atan2(cos(tilt) * sin(ecliptic), cos(ecliptic))
        let declination = asin(sin(tilt) * sin(ecliptic))
        let siderealTime = (280.46062 + 360.98564737 * days + longitude) * rad
        let lat = latitude * rad
        return asin(sin(lat) * sin(declination)
                    + cos(lat) * cos(declination) * cos(siderealTime - ascension)) / rad
    }
}
