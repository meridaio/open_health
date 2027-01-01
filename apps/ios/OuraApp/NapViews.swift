import SwiftUI

/// Compact duration label for daytime naps (e.g. `45m`, `1h 15m`).
func napDurationText(_ minutes: Double) -> String {
    let total = max(0, Int(minutes.rounded()))
    let h = total / 60
    let m = total % 60
    if h > 0 {
        return m > 0 ? "\(h)h \(m)m" : "\(h)h"
    }
    return "\(m)m"
}

/// Home-screen card surfacing pending auto-detected daytime naps for user confirmation
/// before they credit Sleep Score, Sleep Debt, Readiness, or Daytime Stress.
struct PendingNapBanner: View {
    let naps: [NapRow]
    @Environment(\.reloadSummary) private var reloadSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Rule(naps.count == 1 ? "Nap detected" : "\(naps.count) naps detected")
            ForEach(naps) { nap in
                NapPromptRow(nap: nap, showDate: true) { action in
                    applyDecision(nap, action: action)
                }
                if nap.id != naps.last?.id {
                    Rectangle().fill(Obs.rule).frame(height: 0.5)
                }
            }
        }
        .obsCard()
    }

    private func applyDecision(_ nap: NapRow, action: NapPromptAction) {
        switch action {
        case .confirm: try? NapDecisionStore.confirm(nap)
        case .dismiss: try? NapDecisionStore.dismiss(nap)
        }
        reloadSummary()
    }
}

enum NapPromptAction { case confirm, dismiss }

private struct NapPromptRow: View {
    let nap: NapRow
    let showDate: Bool
    let onAction: (NapPromptAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("\(nap.start ?? "–")–\(nap.end ?? "–")")
                    .font(Obs.mono(15, .semibold)).foregroundStyle(Obs.ink)
                Text("· \(napDurationText(nap.duration_min))")
                    .font(Obs.mono(14)).foregroundStyle(Obs.ink2)
                Spacer(minLength: 4)
                if showDate {
                    Text(DayText.short(nap.wake_ymd))
                        .font(Obs.mono(12)).foregroundStyle(Obs.muted)
                }
            }

            if let delta = nap.estimated_sleep_score_delta, delta > 0 {
                Text("+\(Int(delta.rounded())) pts to Sleep Score if confirmed")
                    .font(Obs.prose(13, .medium)).foregroundStyle(Obs.good)
            }

            if let signals = nap.signals, !signals.isEmpty {
                Text(signals.prefix(2).joined(separator: " · "))
                    .font(Obs.prose(13)).foregroundStyle(Obs.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Button {
                    onAction(.confirm)
                } label: {
                    Text("Confirm").font(Obs.prose(14, .semibold)).foregroundStyle(Obs.paper)
                }
                .glassButton(prominent: true)

                Button {
                    onAction(.dismiss)
                } label: {
                    Text("Dismiss").font(Obs.prose(14)).foregroundStyle(Obs.ink2)
                }
                .glassButton()
            }
            .padding(.top, 2)
        }
    }
}

/// Daytime naps card rendered inside `SleepReport` for a specific calendar day.
struct DayNapsSection: View {
    let naps: [NapRow]
    @Environment(\.reloadSummary) private var reloadSummary

    var body: some View {
        if !naps.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                Rule("Daytime naps")
                ForEach(naps) { nap in
                    if nap.isPending {
                        NapPromptRow(nap: nap, showDate: false) { action in
                            switch action {
                            case .confirm: try? NapDecisionStore.confirm(nap)
                            case .dismiss: try? NapDecisionStore.dismiss(nap)
                            }
                            reloadSummary()
                        }
                    } else {
                        confirmedNapRow(nap)
                    }
                    if nap.id != naps.last?.id {
                        Rectangle().fill(Obs.rule).frame(height: 0.5)
                    }
                }
            }
            .obsCard()
        }
    }

    @ViewBuilder private func confirmedNapRow(_ nap: NapRow) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("\(nap.start ?? "–")–\(nap.end ?? "–")")
                    .font(Obs.mono(15, .semibold)).foregroundStyle(Obs.ink)
                Text("· \(napDurationText(nap.duration_min))")
                    .font(Obs.mono(14)).foregroundStyle(Obs.ink2)
                Spacer(minLength: 4)
                Button {
                    try? NapDecisionStore.dismiss(nap)
                    reloadSummary()
                } label: {
                    Text("Dismiss").font(Obs.prose(13)).foregroundStyle(Obs.muted)
                }
                .buttonStyle(.plain)
            }

            let stats = [
                "\(napDurationText(nap.asleep_min)) asleep",
                nap.hr_min.map { "low HR \(Int($0.rounded())) bpm" },
                nap.hrv_ms.map { "HRV \(Int($0.rounded())) ms" },
            ].compactMap { $0 }.joined(separator: " · ")

            Text(stats)
                .font(Obs.mono(13)).foregroundStyle(Obs.muted)

            if nap.isStaged, let stages = nap.stages_5min {
                HypnoCanvas(stages: stages, span: [0, 1]).frame(height: 56)
            }
        }
    }
}
