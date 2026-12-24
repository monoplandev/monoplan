#if canImport(UIKit)
import MonoplanDndCore
import UIKit

/// What a `DndTouchLift` asks of the page it lifts from. Every point is
/// in the scroll view's own coordinates (its content's).
@MainActor
public protocol DndTouchLiftDelegate: AnyObject {
    /// The view a hold at `point` lifts (a row); nil when nothing there
    /// does. Asked once, as the hold comes due.
    func dndTouchLift(_ lift: DndTouchLift, viewToLiftAt point: CGPoint) -> UIView?
    /// The lifted view is under the finger at `point`: on every move of
    /// the finger, and as the page scrolls under a finger at rest.
    func dndTouchLift(_ lift: DndTouchLift, movedTo point: CGPoint)
    /// The finger let go at `point`, or the touch was called off. The
    /// answer is where the card is set down (nil: where it is).
    func dndTouchLift(_ lift: DndTouchLift, endedAt point: CGPoint, cancelled: Bool) -> CGRect?
}

/// The touch list's hold and lift on a scroll view that is not a
/// `DndTouchListView` (the Calendar's collection view,
/// `spec/ios-dnd-plan.md` "The Calendar"): the same hold, the same card
/// under the finger, the same scroll near the top and the foot, and no
/// slots. What is under the card, and what a drop there means, is the
/// delegate's.
@MainActor
public final class DndTouchLift: NSObject, UIGestureRecognizerDelegate {
    public weak var delegate: DndTouchLiftDelegate?
    public unowned let scrollView: UIScrollView

    /// As `DndTouchListView`'s.
    public var holdDuration: TimeInterval = 0.3 { didSet { hold.holdDuration = holdDuration } }
    public var liftScale: CGFloat = 1.1
    public var cardColor: UIColor = .systemBackground
    /// The card's distance from the lifted view's sides.
    public var sideInset: CGFloat = DndTouchRowView.fillInset
    /// False in a harness: every change lands at once.
    public var animates = true

    /// The fill a page gives what a drop would land in: the tint at
    /// the selection's strength, as a picked row's.
    public static func targetFill(tint: UIColor) -> UIColor {
        tint.withAlphaComponent(DndTouchRowView.fillAlpha)
    }

    /// The corners that go with `targetFill`.
    public static let targetCorner: CGFloat = DndTouchRowView.corner

    public private(set) var isLifting = false

    private lazy var hold = DndTouchHoldRecognizer(target: self, action: #selector(onHold))
    private var pending: UIView?
    private var stack: DndTouchDragStack?
    private var autoscroll = DndAutoscroll()
    private var link: CADisplayLink?
    private var lastTick: CFTimeInterval = 0
    /// The finger, in the scroll view's frame (not scrolled).
    private var finger = CGPoint.zero
    private let impact = UIImpactFeedbackGenerator(style: .medium)

    public init(scrollView: UIScrollView) {
        self.scrollView = scrollView
        super.init()
        hold.holdDuration = holdDuration
        hold.delegate = self
        scrollView.addGestureRecognizer(hold)
    }

    public func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard g === hold, !isLifting else { return false }
        pending = delegate?.dndTouchLift(self, viewToLiftAt: hold.startPoint)
        return pending != nil
    }

    @objc private func onHold(_ g: DndTouchHoldRecognizer) {
        let point = g.location(in: scrollView)
        switch g.state {
        case .began:
            let view = pending
            pending = nil
            if let view { begin(view, at: g.startPoint) }
            holdMoved(to: point)
        case .changed:
            holdMoved(to: point)
        case .ended:
            holdEnded(cancelled: false)
        case .cancelled, .failed:
            holdEnded(cancelled: true)
        default:
            break
        }
    }

    /// A finger has rested at `point` for the hold: a harness's way in.
    public func holdBegan(at point: CGPoint) {
        guard !isLifting, let view = delegate?.dndTouchLift(self, viewToLiftAt: point) else { return }
        begin(view, at: point)
    }

    private func begin(_ view: UIView, at point: CGPoint) {
        let host: UIView = scrollView.window ?? scrollView
        let overlay = DndTouchDragStack(frame: host.bounds)
        overlay.tintColor = scrollView.tintColor
        overlay.liftScale = liftScale
        // The picture is taken as the view is now: the page changes
        // its look once told of the first move.
        let frame = view.convert(view.bounds, to: host).insetBy(dx: sideInset, dy: 0)
        let card = DndTouchDragStack.Card(view: picture(of: view), frame: frame, inset: sideInset)

        // From here the touch is the lift's alone.
        scrollView.panGestureRecognizer.isEnabled = false
        scrollView.panGestureRecognizer.isEnabled = true

        host.addSubview(overlay)
        overlay.lift(
            lead: card, others: [], count: 1, touch: scrollView.convert(point, to: host),
            cardColor: cardColor, animated: animates && scrollView.window != nil)
        stack = overlay
        isLifting = true
        finger = fromContent(point)
        impact.impactOccurred()
        autoscroll = DndAutoscroll()
        startLink()
    }

    private func picture(of view: UIView) -> UIView {
        if scrollView.window != nil, let snap = view.snapshotView(afterScreenUpdates: false) {
            snap.autoresizingMask = []
            return snap
        }
        let image = UIGraphicsImageRenderer(bounds: view.bounds).image { view.layer.render(in: $0.cgContext) }
        let picture = UIImageView(image: image)
        picture.contentMode = .left
        return picture
    }

    private func fromContent(_ p: CGPoint) -> CGPoint {
        CGPoint(x: p.x - scrollView.contentOffset.x, y: p.y - scrollView.contentOffset.y)
    }

    private func toContent(_ p: CGPoint) -> CGPoint {
        CGPoint(x: p.x + scrollView.contentOffset.x, y: p.y + scrollView.contentOffset.y)
    }

    /// The finger moved, to `point` of the content.
    public func holdMoved(to point: CGPoint) {
        guard isLifting else { return }
        finger = fromContent(point)
        if let stack { stack.follow(scrollView.convert(point, to: stack)) }
        autoscroll.update(pointer: finger, viewport: viewport)
        delegate?.dndTouchLift(self, movedTo: point)
    }

    public func holdEnded(cancelled: Bool) {
        guard isLifting else { return }
        isLifting = false
        stopLink()
        autoscroll.stop()
        let target = delegate?.dndTouchLift(self, endedAt: toContent(finger), cancelled: cancelled)
        guard let stack else { return }
        self.stack = nil
        stack.land(
            on: target.map { scrollView.convert($0, to: stack).insetBy(dx: sideInset, dy: 0) },
            animated: animates && scrollView.window != nil) {}
    }

    /// Call the lift off (the page is going away).
    public func cancel() {
        holdEnded(cancelled: true)
    }

    // MARK: Autoscroll

    /// Clear of the bars at the top and the foot.
    private var viewport: DndViewport {
        let inset = scrollView.adjustedContentInset
        return DndViewport(
            scrollTop: scrollView.contentOffset.y, width: scrollView.bounds.width,
            height: scrollView.bounds.height - inset.bottom, topInset: inset.top)
    }

    private final class LinkTarget {
        weak var lift: DndTouchLift?
        @MainActor @objc func fire(_ link: CADisplayLink) { lift?.linkFired(link) }
    }

    private func startLink() {
        guard link == nil, scrollView.window != nil else { return }
        let target = LinkTarget()
        target.lift = self
        let l = CADisplayLink(target: target, selector: #selector(LinkTarget.fire))
        l.add(to: .main, forMode: .common)
        lastTick = 0
        link = l
    }

    private func stopLink() {
        link?.invalidate()
        link = nil
    }

    private func linkFired(_ link: CADisplayLink) {
        let dt = lastTick == 0 ? link.duration : link.timestamp - lastTick
        lastTick = link.timestamp
        step(dt: min(dt, 0.1))
    }

    /// Advance the lift's autoscroll by `dt`. The display link's, and a
    /// harness's.
    public func step(dt: TimeInterval) {
        guard isLifting else { return }
        let delta = autoscroll.step(dt: dt)
        guard delta != 0 else { return }
        let inset = scrollView.adjustedContentInset
        let lowest = -inset.top
        let highest = max(lowest, scrollView.contentSize.height + inset.bottom - scrollView.bounds.height)
        let y = min(max(scrollView.contentOffset.y + delta, lowest), highest)
        guard y != scrollView.contentOffset.y else { return }
        scrollView.contentOffset.y = y
        // The finger is where it was; what is under it is not.
        delegate?.dndTouchLift(self, movedTo: toContent(finger))
    }
}
#endif
