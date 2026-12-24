#if canImport(UIKit)
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// A hold: the touch list's drag gesture.
///
/// A finger that rests `holdDuration` without straying begins the
/// gesture where it is, with no travel asked of it. Until then the
/// recogniser stays possible and takes nothing from anyone: a tap
/// still reaches the row's own controls, and a finger that moves
/// before the hold is a scroll. Beginning is what calls the others off.
final class DndTouchHoldRecognizer: UIGestureRecognizer {
    var holdDuration: TimeInterval = 0.3
    /// Travel before the hold that makes it no hold at all.
    var allowableMovement: CGFloat = 8

    /// Where the finger went down, in the recogniser's view.
    private(set) var startPoint = CGPoint.zero
    private weak var touch: UITouch?
    private var timer: Timer?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard touch == nil, touches.count == 1, let first = touches.first else {
            // A second finger: no drag.
            for t in touches where t !== touch { ignore(t, for: event) }
            if state == .possible { state = .failed }
            return
        }
        touch = first
        startPoint = first.location(in: view)
        let t = Timer(timeInterval: holdDuration, repeats: false) { [weak self] _ in
            guard let self, state == .possible, touch != nil else { return }
            state = .began
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch, touches.contains(touch) else { return }
        if state == .began || state == .changed {
            state = .changed
            return
        }
        guard state == .possible else { return }
        let p = touch.location(in: view)
        let travel = hypot(p.x - startPoint.x, p.y - startPoint.y)
        if travel > allowableMovement { state = .failed }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch, touches.contains(touch) else { return }
        state = state == .possible ? .failed : .ended
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch, touches.contains(touch) else { return }
        state = state == .possible ? .failed : .cancelled
    }

    override func reset() {
        super.reset()
        timer?.invalidate()
        timer = nil
        touch = nil
    }
}
#endif
