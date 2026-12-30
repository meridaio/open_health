import XCTest
import SwiftUI
@testable import OuraApp

final class TmpShots: XCTestCase {
    @MainActor func shot<V: View>(_ view: V, _ name: String, dark: Bool = false) throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        try XCTUnwrap(image.jpegData(compressionQuality: 0.55)).write(to: URL(fileURLWithPath: "/tmp/shot-\(name).jpg"))
        window.isHidden = true
    }
    @MainActor func testShots() throws {
        let json = """
        {"activity":[
         {"start_unix":1798373220,"end_unix":1798375620,"start":"2026-12-27 12:07","end":"12:47","duration_min":40,"label":"walking","status":"detected","label_confidence":0.83,"avg_hr":90,"avg_met":3.1,"active_kcal":106},
         {"start_unix":1798392600,"end_unix":1798396380,"start":"2026-12-27 17:30","end":"18:33","duration_min":63,"label":"padel","status":"confirmed","avg_hr":127,"avg_met":6.9,"active_kcal":465},
         {"start_unix":1798400000,"end_unix":1798402400,"start":"2026-12-27 19:33","end":"20:13","duration_min":40,"label":"strength training","status":"detected","learned":true,"label_confidence":0.71,"avg_hr":112,"avg_met":3.9,"active_kcal":180}],
         "activity_dismissed":[{"start_unix":1798387000,"end_unix":1798388000,"start":"2026-12-27 15:56","end":"16:13","duration_min":17,"label":"none"}],
         "activity_names":["padel","walking","running","cycling"],
         "activity_daily":{"2026-12-27":{"steps":12400,"active_kcal":620,"total_kcal":2400,"distance_m":9400}},
         "activity_profile":{"2026-12-27":[\((0..<96).map { $0 > 69 && $0 < 75 ? "6.2" : ($0 > 28 ? "0.\($0 % 9)" : "0") }.joined(separator: ","))]}}
        """
        let s = try JSONDecoder().decode(Summary.self, from: Data(json.utf8))
        let report = NavigationStack { DayReportView(s: s, day: "2026-12-27", tab: .activity) }
        try shot(report, "report")
        try shot(report, "report-dark", dark: true)
        try shot(ScrollView { ActivityList(s: s, day: "2026-12-27").padding(20) }.background(Obs.canvas), "list")
        try shot(ActivityEditor(day: "2026-12-27", session: s.activity[2], names: s.activity_names, onChange: {}), "edit")
        try shot(ActivityEditor(day: "2026-12-27", session: s.activity[1], names: s.activity_names, onChange: {}), "confirmed", dark: true)
        try shot(ActivityEditor(day: "2026-12-27", session: nil, names: s.activity_names, onChange: {}), "add")
    }
}
