import SwiftUI
import WidgetKit
import ActivityKit

/// Live Activity and Dynamic Island UI for active outdoor and indoor runs.
struct RunLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RunActivityAttributes.self) { context in
            RunLockScreenBanner(attributes: context.attributes, state: context.state)
                .activityBackgroundTint(TracenPalette.liveActivityBackground)
                .activitySystemActionForegroundColor(TracenPalette.liveActivityInk)
        } dynamicIsland: { context in
            let isImperial = context.attributes.isImperial
            let isIndoor = context.attributes.isIndoor
            let state = context.state
            let accent = state.isPaused ? TracenPalette.liveActivityCaution : TracenPalette.liveActivityGood

            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        Image(systemName: state.isPaused ? "pause.fill" : "figure.run")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(accent)
                        Text(isIndoor ? "Indoor" : "Run")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(TracenPalette.liveActivityInk)
                        if state.isPaused {
                            Text("PAUSED")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(TracenPalette.liveActivityCaution)
                        }
                    }
                    .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    runTimerText(state: state, size: 22, weight: .semibold)
                        .foregroundStyle(TracenPalette.liveActivityInk)
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 96, alignment: .trailing)
                        .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if isIndoor {
                        HStack {
                            Text("Treadmill timer · no GPS")
                                .font(.system(size: 12))
                                .foregroundStyle(TracenPalette.liveActivityMuted)
                            Spacer()
                            Text(state.isPaused ? "Paused" : "Active")
                                .font(TracenPalette.mono(12, .medium))
                                .foregroundStyle(accent)
                        }
                        .padding(.horizontal, 4)
                        .padding(.top, 4)
                    } else {
                        HStack(spacing: 10) {
                            metricColumn(
                                label: "DIST",
                                value: state.formattedDistanceWithUnit(isImperial: isImperial)
                            )
                            metricColumn(
                                label: "NOW",
                                value: state.formattedPace(state.currentPaceSecPerKm, isImperial: isImperial)
                            )
                            metricColumn(
                                label: "AVG",
                                value: state.formattedPace(state.avgPaceSecPerKm, isImperial: isImperial)
                            )
                            metricColumn(
                                label: "SPLITS",
                                value: "\(state.splitCount)"
                            )
                        }
                        .padding(.horizontal, 4)
                        .padding(.top, 4)
                    }
                }
            } compactLeading: {
                HStack(spacing: 4) {
                    Image(systemName: state.isPaused ? "pause.fill" : "figure.run")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(accent)
                    if isIndoor {
                        Text("Run")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(TracenPalette.liveActivityInk)
                    } else {
                        Text(state.formattedCompactDistance(isImperial: isImperial))
                            .font(TracenPalette.mono(12, .medium))
                            .foregroundStyle(TracenPalette.liveActivityInk)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                }
            } compactTrailing: {
                if !isIndoor, let pace = state.currentPaceSecPerKm ?? state.avgPaceSecPerKm {
                    Text(state.formattedPace(pace, isImperial: isImperial))
                        .font(TracenPalette.mono(12, .semibold))
                        .foregroundStyle(accent)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                } else {
                    runTimerText(state: state, size: 12, weight: .semibold)
                        .foregroundStyle(accent)
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 48, alignment: .trailing)
                }
            } minimal: {
                Image(systemName: state.isPaused ? "pause.fill" : "figure.run")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(accent)
            }
            .keylineTint(accent)
        }
    }

    @ViewBuilder
    private func runTimerText(state: RunActivityAttributes.ContentState, size: CGFloat, weight: Font.Weight) -> some View {
        if state.isPaused {
            Text(state.formattedElapsed)
                .font(TracenPalette.mono(size, weight))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        } else {
            Text(state.timerStartDate(), style: .timer)
                .font(TracenPalette.mono(size, weight))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
    }

    private func metricColumn(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(TracenPalette.liveActivityMuted)
            Text(value)
                .font(TracenPalette.mono(13, .semibold))
                .foregroundStyle(TracenPalette.liveActivityInk)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct RunLockScreenBanner: View {
    let attributes: RunActivityAttributes
    let state: RunActivityAttributes.ContentState

    var body: some View {
        let accent = state.isPaused ? TracenPalette.liveActivityCaution : TracenPalette.liveActivityGood
        let isImperial = attributes.isImperial

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: state.isPaused ? "pause.fill" : "figure.run")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(accent)
                Text(attributes.isIndoor ? "Indoor Run" : "Outdoor Run")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(TracenPalette.liveActivityInk)
                if state.isPaused {
                    Text("PAUSED")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(TracenPalette.liveActivityCaution)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            TracenPalette.liveActivityCaution.opacity(0.18),
                            in: Capsule()
                        )
                }
                Spacer(minLength: 8)
                Group {
                    if state.isPaused {
                        Text(state.formattedElapsed)
                    } else {
                        Text(state.timerStartDate(), style: .timer)
                    }
                }
                .font(TracenPalette.mono(22, .semibold))
                .foregroundStyle(TracenPalette.liveActivityInk)
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: 108, alignment: .trailing)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            }

            if attributes.isIndoor {
                HStack {
                    Text("Treadmill session · no GPS")
                        .font(.system(size: 12))
                        .foregroundStyle(TracenPalette.liveActivityMuted)
                    Spacer()
                    Text(state.isPaused ? "Paused" : "Recording")
                        .font(TracenPalette.mono(12, .medium))
                        .foregroundStyle(accent)
                }
            } else {
                Rectangle()
                    .fill(TracenPalette.liveActivityRule)
                    .frame(height: 0.75)
                HStack(spacing: 12) {
                    bannerMetric("DISTANCE", state.formattedDistanceWithUnit(isImperial: isImperial))
                    bannerMetric("PACE", state.formattedPaceWithUnit(state.currentPaceSecPerKm, isImperial: isImperial))
                    bannerMetric("AVG", state.formattedPace(state.avgPaceSecPerKm, isImperial: isImperial))
                    bannerMetric("SPLITS", "\(state.splitCount)")
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(attributes.isIndoor ? "Indoor run" : "Outdoor run")
        .accessibilityValue(spokenValue(isImperial: isImperial))
    }

    private func bannerMetric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(TracenPalette.liveActivityMuted)
            Text(value)
                .font(TracenPalette.mono(14, .semibold))
                .foregroundStyle(TracenPalette.liveActivityInk)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func spokenValue(isImperial: Bool) -> String {
        let status = state.isPaused ? "Paused" : "Active"
        if attributes.isIndoor {
            return "\(status), elapsed \(state.formattedElapsed)"
        }
        return "\(status), \(state.formattedDistanceWithUnit(isImperial: isImperial)), elapsed \(state.formattedElapsed), \(state.splitCount) splits"
    }
}
