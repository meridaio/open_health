import Foundation
import CoreLocation

/// Live GPS run recorder using CoreLocation. Keeps everything on-device; after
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

    override init() {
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

    func requestPermission() {
        manager.requestWhenInUseAuthorization()
    }

    /// `splitMeters` is the split length (1 km or 1 mi, per the app's unit system);
    /// clamped to at least 1 m so the split loop always advances.
    func start(splitMeters: Double = 1000.0) {
        guard state == .idle else { return }
        locationError = nil
        if authorizationStatus == .notDetermined {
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

        configureBackgroundUpdates(enabled: true)
        manager.startUpdatingLocation()
        startTimer()
        dlog("workout", "run recorder started")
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
    }

    func resume() {
        guard state == .paused else { return }
        activeSegmentStart = Date()
        lastPausedAt = nil
        state = .running
        configureBackgroundUpdates(enabled: true)
        manager.startUpdatingLocation()
        startTimer()
    }

    func discard() {
        stopTimer()
        manager.stopUpdatingLocation()
        configureBackgroundUpdates(enabled: false)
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
    }

    @discardableResult
    func finish(notes: String? = nil, store: WorkoutStore = .shared) throws -> PersonalWorkout {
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
        let workout = PersonalWorkout(
            id: UUID().uuidString,
            sport: .run,
            startUnix: start.timeIntervalSince1970,
            endUnix: end.timeIntervalSince1970,
            durationSeconds: frozenDuration,
            distanceMeters: distanceMeters > 0 ? distanceMeters : nil,
            elevationGainMeters: elevationGainMeters > 0 ? elevationGainMeters : nil,
            poolLengthMeters: nil,
            laps: nil,
            stroke: nil,
            notes: notes?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            createdUnix: end.timeIntervalSince1970
        )

        try store.save(workout, points: recordedPoints)
        dlog("workout", "saved run distance=\(Int(distanceMeters))m duration=\(Int(frozenDuration))s pts=\(recordedPoints.count)")
        discard()
        return workout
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
            self.elapsedSeconds = self.accumulatedActiveSeconds + Date().timeIntervalSince(seg)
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
        guard state == .running else { return }
        // Reject stale or low-accuracy readings.
        guard loc.horizontalAccuracy >= 0, loc.horizontalAccuracy <= 35 else { return }
        guard abs(loc.timestamp.timeIntervalSince(now)) < 15 else { return }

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
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
