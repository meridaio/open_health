import SwiftUI
import WidgetKit

@main
struct TracenWidgetBundle: WidgetBundle {
    var body: some Widget {
        ReadinessVitalsWidget()
        LastNightSleepWidget()
        ReadinessLockScreenWidget()
        BatteryLockScreenWidget()
        RunLiveActivityWidget()
    }
}
