import Foundation
import CoreLocation

/// Live run recorder: GPS outdoors via CoreLocation, or a plain timer for indoor
/// (treadmill) runs, which never touch location. Keeps everything on-device; after
/// finishing, the saved run is written into `oura.db` and automatically overlaid with
/// ring HR/MET streams as soon as your Gen 4 ring syncs.
final class RunRecorder: NSObject, ObservableObject, CLLocationManagerDelegate {
    enum State: Equatable {
        case idle
        case running
        case paused
    }

    struct Split: Identifiable, Equatable {
        let index: Int          // 1-based km or mi index
        let durationSeconds: Double
        var id: Int { index }
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var elapsedSeconds: Double = 0
    @Published private(set) var distanceMeters: Double = 0
    @Published private(set) var elevationGainMeters: Double = 0
    @Published private(set) var currentPaceSecPerKm: Double?
    @Published private(set) var points: [RoutePoint] = []
    @Published private(set) var splits: [Split] = []
    @Published private(set) var authorizationStatus: CLAuthorizationStatus
    @Published private(set) var locationError: String?
    /// True while the current run is an indoor one, recorded without GPS.
    @Published private(set) var isIndoor = false

    private let manager = CLLocationManager()
    private var timer: Timer?
    private var startedAt: Date?
    private var activeSegmentStart: Date?
    private var lastPausedAt: Date?
    private var accumulatedActiveSeconds: Double = 0
    private var lastAcceptedLocation: CLLocation?
    private var lastElevationReference: Double?
    private var lastSplitElapsed: Double = 0
    private var nextSplitMeters: Double = 1000.0
    /// Split length for the current run (1 km or 1 mi), latched by `start(splitMeters:)`.
    private var activeSplitMeters: Double = 1000.0
    private var recentWindow: [(ts: Double, cumDist: Double)] = []
    private let defaults: UserDefaults
    private let liveActivity = RunLiveActivityController()

    /// Without location updates iOS suspends the app when the screen locks and may end
    /// it, so an indoor run's clock is saved and picked up by `restoreIndoorRun()`.
    private struct IndoorSnapshot: Codable {
        var startedAt: Date
        var activeSegmentStart: Date?
        var lastPausedAt: Date?
        var accumulatedActiveSeconds: Double
    }
    private static let indoorSnapshotKey = "openoura.indoorRunInProgress"

    static func hasIndoorRunInProgress(defaults: UserDefaults = .standard) -> Bool {
        defaults.data(forKey: indoorSnapshotKey) != nil
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.authorizationStatus = manager.authorizationStatus
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.activityType = .fitness
        manager.distanceFilter = 5
        manager.pausesLocationUpdatesAutomatically = false
    }

    var avgPaceSecPerKm: Double? {
        guard distanceMeters >= 50, elapsedSeconds >= 5 else { return nil }
        return elapsedSeconds / (distanceMeters / 1000.0)
    }

    private func currentActivityState(isPausedOverride: Bool? = nil, at now: Date = Date()) -> RunActivityAttributes.ContentState {
        RunActivityAttributes.ContentState(
            elapsedSec: elapsedSeconds,
            distanceMeters: distanceMeters,
            currentPaceSecPerKm: currentPaceSecPerKm,
            avgPaceSecPerKm: avgPaceSecPerKm,
            splitCount: splits.count,
            isPaused: isPausedOverride ?? (state == .paused),
            measuredAt: now
        )
    }

    func requestPermission() {
        manager.requestWhenInUseAuthorization()
    }

    /// `splitMeters` is the split length (1 km or 1 mi, per the app's unit system);
    /// clamped to at least 1 m so the split loop always advances. An `indoor` run only
    /// keeps time: location is neither requested nor started.
    func start(splitMeters: Double = 1000.0, indoor: Bool = false) {
        guard state == .idle else { return }
        isIndoor = indoor
        locationError = nil
        if !indoor, authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        }
        startedAt = Date()
        activeSegmentStart = startedAt
        lastPausedAt = nil
        accumulatedActiveSeconds = 0
        elapsedSeconds = 0
        distanceMeters = 0
        elevationGainMeters = 0
        currentPaceSecPerKm = nil
        points = []
        splits = []
        lastAcceptedLocation = nil
        lastElevationReference = nil
        lastSplitElapsed = 0
        activeSplitMeters = splitMeters.isFinite ? max(1.0, splitMeters) : 1000.0
        nextSplitMeters = activeSplitMeters
        recentWindow = []
        state = .running

        startLocationUpdates()
        startTimer()
        saveIndoorSnapshot()
        if let startedAt {
            liveActivity.start(
                isIndoor: indoor,
                unitSystemRaw: UnitSystem.current.rawValue,
                startedAt: startedAt,
                state: currentActivityState(isPausedOverride: false)
            )
        }
        dlog("workout", "run recorder started indoor=\(indoor)")
    }

    func pause() {
        guard state == .running else { return }
        let now = Date()
        if let seg = activeSegmentStart {
            accumulatedActiveSeconds += now.timeIntervalSince(seg)
            elapsedSeconds = accumulatedActiveSeconds
        }
        lastPausedAt = now
        activeSegmentStart = nil
        lastAcceptedLocation = nil
        currentPaceSecPerKm = nil
        state = .paused
        manager.stopUpdatingLocation()
        configureBackgroundUpdates(enabled: false)
        stopTimer()
        saveIndoorSnapshot()
        liveActivity.update(state: currentActivityState(isPausedOverride: true, at: now), force: true, now: now)
    }

    func resume() {
        guard state == .paused else { return }
        let now = Date()
        activeSegmentStart = now
        lastPausedAt = nil
        state = .running
        startLocationUpdates()
        startTimer()
        saveIndoorSnapshot()
        liveActivity.update(state: currentActivityState(isPausedOverride: false, at: now), force: true, now: now)
    }

    /// Pick up an indoor run that was in progress when the app was closed. The clock
    /// includes the time the app was closed, unless the run was paused.
    func restoreIndoorRun() {
        guard state == .idle,
              let data = defaults.data(forKey: Self.indoorSnapshotKey) else { return }
        guard let saved = try? JSONDecoder().decode(IndoorSnapshot.self, from: data) else {
            defaults.removeObject(forKey: Self.indoorSnapshotKey)
            return
        }
        isIndoor = true
        locationError = nil
        startedAt = saved.startedAt
        activeSegmentStart = saved.activeSegmentStart
        lastPausedAt = saved.lastPausedAt
        accumulatedActiveSeconds = saved.accumulatedActiveSeconds
        elapsedSeconds = saved.accumulatedActiveSeconds
        if let seg = saved.activeSegmentStart {
            elapsedSeconds += Date().timeIntervalSince(seg)
            state = .running
            startTimer()
        } else {
            state = .paused
        }
        liveActivity.reconnectOrStart(
            isIndoor: true,
            unitSystemRaw: UnitSystem.current.rawValue,
            startedAt: saved.startedAt,
            state: currentActivityState()
        )
        dlog("workout", "restored indoor run elapsed=\(Int(elapsedSeconds))s")
    }

    func discard() {
        let finalState = currentActivityState(isPausedOverride: true)
        stopTimer()
        manager.stopUpdatingLocation()
        configureBackgroundUpdates(enabled: false)
        if isIndoor { defaults.removeObject(forKey: Self.indoorSnapshotKey) }
        isIndoor = false
        state = .idle
        startedAt = nil
        activeSegmentStart = nil
        lastPausedAt = nil
        accumulatedActiveSeconds = 0
        elapsedSeconds = 0
        distanceMeters = 0
        elevationGainMeters = 0
        currentPaceSecPerKm = nil
        points = []
        splits = []
        lastAcceptedLocation = nil
        lastElevationReference = nil
        recentWindow = []
        liveActivity.end(finalState: finalState)
    }

    /// Read a typed treadmill distance, in the app's unit, as meters. Blank means the
    /// distance wasn't given (nil); anything but a positive number throws.
    static func indoorDistanceMeters(from entry: String, units: UnitSystem) throws -> Double? {
        let text = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        // Decimal pads type a comma in many regions.
        guard let value = Double(text.replacingOccurrences(of: ",", with: ".")),
              value.isFinite, value > 0 else { throw DistanceEntryError() }
        return value * units.metersPerDistanceUnit
    }

    struct DistanceEntryError: LocalizedError {
        var errorDescription: String? {
            "Enter the distance as a number, such as 5.2, or leave it blank."
        }
    }

    /// `indoorDistanceMeters` is the treadmill's own reading; it's ignored for GPS runs.
    @discardableResult
    func finish(notes: String? = nil, indoorDistanceMeters: Double? = nil,
                store: WorkoutStore = .shared) throws -> PersonalWorkout {
        // Transition cleanly into `.paused` first so elapsed time is frozen ONCE and
        // activeSegmentStart is cleared. If `store.save` throws, the UI honestly shows
        // the run as paused (matching stopped GPS/timer) and retrying `finish` never
        // double-counts the final segment.
        if state == .running {
            pause()
        }

        let end = lastPausedAt ?? Date()
        let frozenDuration = max(accumulatedActiveSeconds, 1)
        let start = startedAt ?? end.addingTimeInterval(-frozenDuration)
        let recordedPoints = points
        let distance = isIndoor ? (indoorDistanceMeters ?? 0) : distanceMeters
        let workout = PersonalWorkout(
            id: UUID().uuidString,
            sport: .run,
            startUnix: start.timeIntervalSince1970,
            endUnix: end.timeIntervalSince1970,
            durationSeconds: frozenDuration,
            distanceMeters: distance > 0 ? distance : nil,
            elevationGainMeters: elevationGainMeters > 0 ? elevationGainMeters : nil,
            poolLengthMeters: nil,
            laps: nil,
            stroke: nil,
            notes: notes?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            createdUnix: end.timeIntervalSince1970,
            indoor: isIndoor
        )

        try store.save(workout, points: recordedPoints)
        dlog("workout", "saved run indoor=\(isIndoor) distance=\(Int(distance))m duration=\(Int(frozenDuration))s pts=\(recordedPoints.count)")
        discard()
        return workout
    }

    private func saveIndoorSnapshot() {
        guard isIndoor, let startedAt else { return }
        let snapshot = IndoorSnapshot(
            startedAt: startedAt,
            activeSegmentStart: activeSegmentStart,
            lastPausedAt: lastPausedAt,
            accumulatedActiveSeconds: accumulatedActiveSeconds
        )
        defaults.set(try? JSONEncoder().encode(snapshot), forKey: Self.indoorSnapshotKey)
    }

    private func startLocationUpdates() {
        guard !isIndoor else { return }
        configureBackgroundUpdates(enabled: true)
        manager.startUpdatingLocation()
    }

    private func configureBackgroundUpdates(enabled: Bool) {
        // Only enable background updates when Info.plist declares UIBackgroundModes=location.
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        guard modes.contains("location") else { return }
        manager.allowsBackgroundLocationUpdates = enabled
        manager.showsBackgroundLocationIndicator = enabled
    }

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self, self.state == .running, let seg = self.activeSegmentStart else { return }
            let now = Date()
            self.elapsedSeconds = self.accumulatedActiveSeconds + now.timeIntervalSince(seg)
            self.liveActivity.update(state: self.currentActivityState(isPausedOverride: false, at: now), force: false, now: now)
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    // MARK: CLLocationManagerDelegate

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        DispatchQueue.main.async {
            self.authorizationStatus = manager.authorizationStatus
            if self.authorizationStatus == .denied || self.authorizationStatus == .restricted {
                self.locationError = "Location access is off. Enable it in Settings to record GPS runs."
            } else {
                self.locationError = nil
            }
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if let clErr = error as? CLError, clErr.code == .locationUnknown { return }
        DispatchQueue.main.async {
            self.locationError = error.localizedDescription
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard state == .running else { return }
        let now = Date()
        for loc in locations {
            ingestLocation(loc, now: now)
        }
    }

    /// Process a single GPS fix while running. Internal so unit tests can feed
    /// deterministic `CLLocation` sequences and verify pace/split math directly.
    func ingestLocation(_ loc: CLLocation, now: Date = Date()) {
        guard state == .running, !isIndoor else { return }
        // Reject stale or low-accuracy readings.
        guard loc.horizontalAccuracy >= 0, loc.horizontalAccuracy <= 35 else { return }
        guard abs(loc.timestamp.timeIntervalSince(now)) < 15 else { return }

        let previousSplitCount = splits.count
        let ts = loc.timestamp.timeIntervalSince1970
        if let prev = lastAcceptedLocation {
            let dt = loc.timestamp.timeIntervalSince(prev.timestamp)
            guard dt > 0.2 else { return }
            let d = loc.distance(from: prev)
            // Filter GPS teleport spikes (> 12 m/s ~ 43 km/h).
            if d / dt > 12.0 { return }
            if d < 1.5 { return }
            distanceMeters += d

            while distanceMeters >= nextSplitMeters {
                let currentElapsed = accumulatedActiveSeconds + (activeSegmentStart.map { now.timeIntervalSince($0) } ?? 0)
                let splitSec = max(1, currentElapsed - lastSplitElapsed)
                splits.append(Split(index: splits.count + 1, durationSeconds: splitSec))
                lastSplitElapsed = currentElapsed
                nextSplitMeters += activeSplitMeters
            }
        }

        // Smooth vertical jitter: count elevation gain once climbed >= 2 m above reference.
        if loc.verticalAccuracy >= 0, loc.verticalAccuracy <= 25 {
            if let ref = lastElevationReference {
                let diff = loc.altitude - ref
                if diff >= 2.0 {
                    elevationGainMeters += diff
                    lastElevationReference = loc.altitude
                } else if diff <= -2.0 {
                    lastElevationReference = loc.altitude
                }
            } else {
                lastElevationReference = loc.altitude
            }
        }

        lastAcceptedLocation = loc
        let pt = RoutePoint(
            seq: points.count,
            tsUnix: ts,
            lat: loc.coordinate.latitude,
            lon: loc.coordinate.longitude,
            altMeters: loc.verticalAccuracy >= 0 ? loc.altitude : nil,
            speedMps: loc.speed >= 0 ? loc.speed : nil,
            horizontalAccuracyMeters: loc.horizontalAccuracy
        )
        points.append(pt)

        // Exact telescoping rolling pace over the last ~25 s: both distance and time
        // span `[first.ts, last.ts]` so fix cadence never biases the pace readout.
        recentWindow.append((ts: ts, cumDist: distanceMeters))
        recentWindow.removeAll { ts - $0.ts > 25 }
        if let first = recentWindow.first, let last = recentWindow.last {
            let winDist = last.cumDist - first.cumDist
            let winTime = last.ts - first.ts
            if winDist >= 30, winTime >= 5 {
                currentPaceSecPerKm = winTime / (winDist / 1000.0)
            }
        }

        let splitAdded = splits.count > previousSplitCount
        liveActivity.update(state: currentActivityState(isPausedOverride: false, at: now), force: splitAdded, now: now)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
