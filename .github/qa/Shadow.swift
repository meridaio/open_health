import SwiftUI
// Preview only: `-anchor 0.5` opens every vertical scroll view part-way down.
struct ScrollView<Content: View>: View {
    var axes: Axis.Set; var indicators: Bool; let content: Content
    init(_ axes: Axis.Set = .vertical, showsIndicators: Bool = true, @ViewBuilder content: () -> Content) {
        self.axes = axes; indicators = showsIndicators; self.content = content()
    }
    static var y: CGFloat { CGFloat(UserDefaults.standard.double(forKey: "anchor")) }
    var body: some View {
        SwiftUI.ScrollView(axes, showsIndicators: indicators) { content }
            .defaultScrollAnchor(axes == .vertical && Self.y > 0 ? UnitPoint(x: 0.5, y: Self.y) : nil)
    }
}
