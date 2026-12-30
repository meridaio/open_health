import SwiftUI
import UIKit

/// Touch scrubbing for a chart inside a scroll view: a sideways drag, or a short hold, moves
/// the marker, and a swipe that is mostly up or down scrolls the page. A SwiftUI
/// `DragGesture` claims the touch before its direction is known, so this uses UIKit
/// recognizers, which can decline a vertical one. Put it in an `.overlay` on the plot; `x`
/// is in the overlay's own coordinates.
struct ChartScrub: UIViewRepresentable {
    let onMove: (CGFloat) -> Void
    var onEnd: () -> Void = {}
    /// Also report quick taps, for charts whose selection stays after the touch.
    var tapSelects = false

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        let c = context.coordinator
        c.pan.addTarget(c, action: #selector(Coordinator.scrub(_:)))
        c.pan.maximumNumberOfTouches = 1
        c.pan.delegate = c
        view.addGestureRecognizer(c.pan)
        let hold = UILongPressGestureRecognizer(target: c, action: #selector(Coordinator.scrub(_:)))
        hold.minimumPressDuration = 0.2
        view.addGestureRecognizer(hold)
        if tapSelects {
            view.addGestureRecognizer(UITapGestureRecognizer(target: c, action: #selector(Coordinator.tap(_:))))
        }
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { context.coordinator.scrubber = self }
    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var scrubber: ChartScrub
        let pan = UIPanGestureRecognizer()
        init(_ scrubber: ChartScrub) { self.scrubber = scrubber }

        @objc func scrub(_ g: UIGestureRecognizer) {
            switch g.state {
            case .began, .changed: scrubber.onMove(g.location(in: g.view).x)
            case .ended, .cancelled, .failed: scrubber.onEnd()
            default: break
            }
        }

        @objc func tap(_ g: UITapGestureRecognizer) { scrubber.onMove(g.location(in: g.view).x) }

        /// Only a mostly sideways drag is ours.
        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard g === pan else { return true }
            let v = pan.velocity(in: pan.view)
            return abs(v.x) > abs(v.y)
        }

        /// The page's scroll, and iOS 26's swipe back from anywhere, wait for that decision.
        /// The swipe back from the screen edge doesn't.
        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            other is UIPanGestureRecognizer && !(other is UIScreenEdgePanGestureRecognizer)
        }
    }
}
