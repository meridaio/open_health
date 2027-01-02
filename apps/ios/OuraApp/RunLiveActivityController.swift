import Foundation
import ActivityKit

/// Owns the ActivityKit lifecycle for an active run, throttling routine updates
/// to roughly every 3 seconds while forwarding pause/resume/split transitions
/// immediately. No-ops gracefully when Live Activities are disabled or in XCTest.
final class RunLiveActivityController {
    static let defaultMinUpdateInterval: TimeInterval = 3.0

    private let minUpdateInterval: TimeInterval
    private var activity: Activity<RunActivityAttributes>?
    private var lastUpdateAt: Date?
    private var lastSplitCount: Int = 0
    private var lastPaused: Bool = false

    init(minUpdateInterval: TimeInterval = defaultMinUpdateInterval) {
        self.minUpdateInterval = minUpdateInterval
    }

    private var isAvailable: Bool {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return false }
        return ActivityAuthorizationInfo().areActivitiesEnabled
    }

    /// Pure throttling predicate used to avoid waking ActivityKit every second.
    static func shouldUpdate(
        lastUpdate: Date?,
        now: Date,
        lastSplitCount: Int,
        newSplitCount: Int,
        lastPaused: Bool,
        newPaused: Bool,
        force: Bool = false,
        minInterval: TimeInterval = defaultMinUpdateInterval
    ) -> Bool {
        if force || lastUpdate == nil { return true }
        if newPaused != lastPaused { return true }
        if newSplitCount != lastSplitCount { return true }
        guard let lastUpdate else { return true }
        return now.timeIntervalSince(lastUpdate) >= minInterval
    }

    func start(
        isIndoor: Bool,
        unitSystemRaw: String,
        startedAt: Date,
        state: RunActivityAttributes.ContentState,
        now: Date = Date()
    ) {
        guard isAvailable else { return }
        if let existing = activity ?? Activity<RunActivityAttributes>.activities.first {
            activity = existing
            let content = ActivityContent(state: state, staleDate: nil)
            lastUpdateAt = now
            lastSplitCount = state.splitCount
            lastPaused = state.isPaused
            Task { await existing.update(content) }
            return
        }

        let attributes = RunActivityAttributes(
            isIndoor: isIndoor,
            unitSystemRaw: unitSystemRaw,
            startedAt: startedAt
        )
        let content = ActivityContent(state: state, staleDate: nil)
        do {
            activity = try Activity.request(
                attributes: attributes,
                content: content,
                pushType: nil
            )
            lastUpdateAt = now
            lastSplitCount = state.splitCount
            lastPaused = state.isPaused
            dlog("activity", "started run live activity indoor=\(isIndoor)")
        } catch {
            dlog("activity", "failed to start run live activity: \(error.localizedDescription)")
        }
    }

    func reconnectOrStart(
        isIndoor: Bool,
        unitSystemRaw: String,
        startedAt: Date,
        state: RunActivityAttributes.ContentState,
        now: Date = Date()
    ) {
        guard isAvailable else { return }
        if let existing = Activity<RunActivityAttributes>.activities.first {
            activity = existing
            update(state: state, force: true, now: now)
        } else {
            start(
                isIndoor: isIndoor,
                unitSystemRaw: unitSystemRaw,
                startedAt: startedAt,
                state: state,
                now: now
            )
        }
    }

    func update(
        state: RunActivityAttributes.ContentState,
        force: Bool = false,
        now: Date = Date()
    ) {
        guard isAvailable else { return }
        guard let active = activity ?? Activity<RunActivityAttributes>.activities.first else { return }
        activity = active
        guard Self.shouldUpdate(
            lastUpdate: lastUpdateAt,
            now: now,
            lastSplitCount: lastSplitCount,
            newSplitCount: state.splitCount,
            lastPaused: lastPaused,
            newPaused: state.isPaused,
            force: force,
            minInterval: minUpdateInterval
        ) else {
            return
        }
        lastUpdateAt = now
        lastSplitCount = state.splitCount
        lastPaused = state.isPaused
        let content = ActivityContent(state: state, staleDate: nil)
        Task { await active.update(content) }
    }

    func end(finalState: RunActivityAttributes.ContentState) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            resetTracking()
            return
        }
        let targets: [Activity<RunActivityAttributes>]
        if let active = activity {
            let extras = Activity<RunActivityAttributes>.activities.filter { $0.id != active.id }
            targets = [active] + extras
        } else {
            targets = Activity<RunActivityAttributes>.activities
        }
        resetTracking()
        guard !targets.isEmpty else { return }
        let content = ActivityContent(state: finalState, staleDate: nil)
        Task {
            for target in targets {
                await target.end(content, dismissalPolicy: .immediate)
            }
        }
        dlog("activity", "ended run live activity")
    }

    private func resetTracking() {
        activity = nil
        lastUpdateAt = nil
        lastSplitCount = 0
        lastPaused = false
    }
}
