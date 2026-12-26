#if canImport(UIKit)
import MonoplanDndCore
import UIKit

/// One lane of a `DndTouchBoardView`: its cards, top to bottom.
public struct DndTouchLane: Equatable {
    public var id: String
    public var title: String
    public var keys: [String]
    /// False: the lane keeps an order of its own (a board's Done, by
    /// time). A drag over it opens no slot, and what is dropped there
    /// goes to its top. Its own cards still lift, to go to another
    /// lane, but never reorder within it: one let go over its own
    /// lane goes back where it was.
    public var slots: Bool

    public init(id: String, title: String, keys: [String], slots: Bool = true) {
        self.id = id
        self.title = title
        self.keys = keys
        self.slots = slots
    }
}

/// Makes and fills the cards' content, as a list's rows
/// (`DndTouchListDataSource`).
@MainActor
public protocol DndTouchBoardDataSource: AnyObject {
    func dndTouchBoardMakeContent(_ board: DndTouchBoardView) -> UIView
    func dndTouchBoard(_ board: DndTouchBoardView, configure content: UIView, for key: String)
}

@MainActor
public protocol DndTouchBoardDelegate: AnyObject {
    /// Cards were dropped in the lane `lane` (their own or another),
    /// directly above its card `before` (nil: at its end, and always
    /// nil for a lane with no slots). The board already has them
    /// there; the host persists the move and confirms with `setLanes`.
    func dndTouchBoard(_ board: DndTouchBoardView, didMove keys: [String], to lane: String, before: String?)
    func dndTouchBoardDidPullToRefresh(_ board: DndTouchBoardView)
    /// Another lane is the one in view (`shownLane`): a swipe came to
    /// rest on it, a held card brought it in, or a reveal went to it.
    func dndTouchBoard(_ board: DndTouchBoardView, didShow lane: String)
}

public extension DndTouchBoardDelegate {
    func dndTouchBoardDidPullToRefresh(_ board: DndTouchBoardView) {}
    func dndTouchBoard(_ board: DndTouchBoardView, didShow lane: String) {}
}

/// A board for a finger (`spec/ios-dnd-plan.md` "The board"): lanes of
/// `DndTouchListView` side by side, one in view at a time with the
/// edges of those beside it showing. A swipe sideways goes from lane
/// to lane. A hold lifts a card, as a list's row; over another lane
/// the cards there part for it (`setForeignHover`), and held at the
/// screen's edge the board goes on to the next lane.
public final class DndTouchBoardView: UIView, UIScrollViewDelegate {
    public weak var dataSource: DndTouchBoardDataSource?
    public weak var delegate: DndTouchBoardDelegate?

    /// A card's height, and the gap under it.
    public var cardHeight: CGFloat = 64 { didSet { if cardHeight != oldValue { applyMetrics() } } }
    public var cardGap: CGFloat = 8 { didSet { if cardGap != oldValue { applyMetrics() } } }
    /// How much of the lane before and the lane after shows.
    public var peek: CGFloat = 20 { didSet { setNeedsLayout() } }
    public var laneGap: CGFloat = 10 { didSet { setNeedsLayout() } }
    /// The widest a lane gets, where the screen has room for several.
    public var maxLaneWidth: CGFloat = 360 { didSet { setNeedsLayout() } }
    /// Room left under every lane's last card (a bar over the board's
    /// foot), beyond the safe area's.
    public var footClearance: CGFloat = 0 { didSet { for lane in lanes { lane.list.scrollView.contentInset.bottom = footClearance } } }
    /// A lane has no ground of its own by default: its cards sit on
    /// the page's, in a fill that shows against it.
    public var laneColor: UIColor = .clear { didSet { for lane in lanes { lane.backgroundColor = laneColor } } }
    public var cardColor: UIColor = .secondarySystemBackground { didSet { for lane in lanes { lane.paint(card: cardColor) } } }
    /// False in a harness: every change lands at once.
    public var animates = true { didSet { for lane in lanes { lane.list.animates = animates } } }

    /// A finger this near a side of the board, with a card, is asking
    /// for the next lane; how long it waits there for the first, and
    /// for each one after.
    public var edgeZone: CGFloat = 36
    public var edgeDelay: TimeInterval = 0.25
    public var edgeRepeat: TimeInterval = 0.8

    public let strip = UIScrollView()
    private var lanes: [LaneView] = []
    private var data: [DndTouchLane] = []
    /// The lane in view (the first, where several are).
    public private(set) var shownLane = 0 {
        didSet {
            guard shownLane != oldValue, data.indices.contains(shownLane) else { return }
            delegate?.dndTouchBoard(self, didShow: data[shownLane].id)
        }
    }
    /// The id of the lane in view; nil with no lanes.
    public var shownLaneId: String? { data.indices.contains(shownLane) ? data[shownLane].id : nil }
    private var laidOutWidth: CGFloat = 0
    private var dragStartLane = 0

    /// The drag in flight: the lane it was lifted from, and the finger
    /// in this view's coordinates.
    private var dragging: (source: LaneView, finger: CGPoint)?
    /// The side a held card is asking to go to (-1, 1), with its timer.
    private var edge: (side: Int, timer: Timer)?
    private let tick = UISelectionFeedbackGenerator()

    public override init(frame: CGRect) {
        super.init(frame: frame)
        strip.delegate = self
        strip.showsHorizontalScrollIndicator = false
        strip.showsVerticalScrollIndicator = false
        strip.alwaysBounceHorizontal = true
        strip.decelerationRate = .fast
        strip.contentInsetAdjustmentBehavior = .never
        strip.clipsToBounds = false
        addSubview(strip)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError() }

    // MARK: The host's side

    /// The lanes, left to right. Cards already shown keep their
    /// content: call `reloadContent` when what they say changed.
    public func setLanes(_ next: [DndTouchLane]) {
        guard next != data else { return }
        let rebuilt = next.map(\.id) != data.map(\.id)
        data = next
        if rebuilt {
            for lane in lanes { lane.removeFromSuperview() }
            lanes = next.map { makeLane($0) }
            shownLane = min(shownLane, max(lanes.count - 1, 0))
            laidOutWidth = 0
            setNeedsLayout()
        }
        for (lane, d) in zip(lanes, next) { lane.take(d) }
    }

    /// Fill every card on screen again.
    public func reloadContent() {
        for lane in lanes { lane.list.reloadContent() }
    }

    /// Bring lane `index` into view.
    public func show(lane index: Int, animated: Bool = true) {
        guard lanes.indices.contains(index) else { return }
        shownLane = index
        layoutIfNeeded()
        let x = offset(of: index)
        guard x != strip.contentOffset.x else { return }
        strip.setContentOffset(CGPoint(x: x, y: 0), animated: animated && animates && window != nil)
    }

    /// Bring `key`'s card into view: its lane, then the card in it.
    /// False when no lane has it. `mark` as the list's.
    @discardableResult
    public func reveal(_ key: String, animated: Bool = true, mark: Bool = false) -> Bool {
        guard let index = data.firstIndex(where: { $0.keys.contains(key) }) else { return false }
        show(lane: index, animated: animated)
        return lanes[index].list.reveal(key, animated: animated, mark: mark)
    }

    /// The lanes' lists, left to right. For a harness.
    public var lists: [DndTouchListView] { lanes.map(\.list) }
    public var laneFrames: [CGRect] { lanes.map { strip.convert($0.frame, to: self) } }
    /// The lanes lit as what a drop would land in. For a harness.
    public var litLanes: [String] { lanes.filter(\.lit).map(\.data.id) }

    private func makeLane(_ d: DndTouchLane) -> LaneView {
        let lane = LaneView(data: d)
        lane.backgroundColor = laneColor
        lane.paint(card: cardColor)
        let list = lane.list
        list.animates = animates
        list.picks = false
        list.tracksBars = false
        list.scrollView.contentInset.bottom = footClearance
        list.dataSource = self
        list.delegate = self
        list.dragDelegate = self
        strip.addSubview(lane)
        applyMetrics(lane)
        return lane
    }

    private func applyMetrics() {
        for lane in lanes { applyMetrics(lane) }
    }

    private func applyMetrics(_ lane: LaneView) {
        lane.list.model.config.placeholderGap = cardGap
        lane.list.itemHeight = cardHeight + cardGap
    }

    // MARK: Layout

    private var sideMargin: CGFloat { peek + laneGap }
    private var laneWidth: CGFloat { max(min(bounds.width - 2 * sideMargin, maxLaneWidth), 1) }
    private var laneStep: CGFloat { laneWidth + laneGap }
    private var maxOffset: CGFloat { max(strip.contentSize.width - strip.bounds.width, 0) }

    private func offset(of index: Int) -> CGFloat {
        min(CGFloat(index) * laneStep, maxOffset)
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        if strip.frame != bounds { strip.frame = bounds }
        guard bounds.width > 0 else { return }
        let width = laneWidth
        for (i, lane) in lanes.enumerated() {
            let frame = CGRect(
                x: sideMargin + CGFloat(i) * laneStep, y: Self.topMargin,
                width: width, height: max(bounds.height - Self.topMargin, 0))
            if lane.frame != frame { lane.frame = frame }
        }
        let content = CGSize(
            width: 2 * sideMargin + CGFloat(lanes.count) * width + CGFloat(max(lanes.count - 1, 0)) * laneGap,
            height: bounds.height)
        if strip.contentSize != content { strip.contentSize = content }
        // A new width (a turn of the phone) keeps the lane in view.
        if laidOutWidth != bounds.width {
            laidOutWidth = bounds.width
            strip.contentOffset = CGPoint(x: offset(of: shownLane), y: 0)
        }
    }

    private static let topMargin: CGFloat = 8

    // MARK: Lane to lane

    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        dragStartLane = nearestLane(to: scrollView.contentOffset.x)
    }

    /// A swipe comes to rest on a lane: the next one over for a flick,
    /// else the nearest.
    public func scrollViewWillEndDragging(
        _ scrollView: UIScrollView, withVelocity velocity: CGPoint,
        targetContentOffset: UnsafeMutablePointer<CGPoint>
    ) {
        var index = nearestLane(to: scrollView.contentOffset.x)
        if abs(velocity.x) > 0.3 {
            index = dragStartLane + (velocity.x > 0 ? 1 : -1)
        }
        index = min(max(index, 0), max(lanes.count - 1, 0))
        shownLane = index
        targetContentOffset.pointee.x = offset(of: index)
    }

    private func nearestLane(to x: CGFloat) -> Int {
        min(max(Int((x / laneStep).rounded()), 0), max(lanes.count - 1, 0))
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // The board slid under a card held still: what is under the
        // finger is another lane now.
        guard let dragging else { return }
        dragging.source.list.dragShifted(to: dragging.source.list.convert(dragging.finger, from: self))
    }

    // MARK: A card in the air

    /// The lane a finger at `point` (this view's) is over: the gaps
    /// between lanes belong to the nearer one, and the margins before
    /// the first lane and after the last to those.
    private func lane(at point: CGPoint) -> LaneView? {
        let x = point.x + strip.contentOffset.x
        return lanes.min { abs($0.frame.midX - x) < abs($1.frame.midX - x) }
    }

    private func hover(_ source: LaneView, at finger: CGPoint) {
        dragging = (source, finger)
        let target = lane(at: finger)
        let probe = source.list.model.drag?.probeDy ?? 0
        for lane in lanes {
            let over = lane === target && lane !== source
            lane.lit = over
            guard over, lane.data.slots else {
                lane.list.clearForeignHover()
                continue
            }
            // Over the lane's header, or the gap beside it, is over
            // the lane: the point is brought onto its list.
            var p = lane.list.convert(finger, from: self)
            p.x = min(max(p.x, 0), max(lane.list.bounds.width - 1, 0))
            p.y = min(max(p.y, 0), max(lane.list.bounds.height - 1, 0))
            lane.list.setForeignHover(at: p, probeDy: probe)
        }
        watchEdge(finger)
    }

    /// A card held at a side of the board goes on to the lane that way.
    private func watchEdge(_ finger: CGPoint) {
        var side = 0
        if finger.x < edgeZone, strip.contentOffset.x > 0.5 { side = -1 }
        if finger.x > bounds.width - edgeZone, strip.contentOffset.x < maxOffset - 0.5 { side = 1 }
        guard side != edge?.side ?? 0 else { return }
        edge?.timer.invalidate()
        edge = nil
        if side != 0 { armEdge(side, after: edgeDelay) }
    }

    private func armEdge(_ side: Int, after delay: TimeInterval) {
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.edgeFired() }
        }
        RunLoop.main.add(timer, forMode: .common)
        edge = (side, timer)
    }

    /// The wait at the edge is over: the next lane that way comes in,
    /// and the one after it if the finger stays.
    public func edgeFired() {
        guard let side = edge?.side, dragging != nil else { return }
        edge?.timer.invalidate()
        edge = nil
        let next = nearestLane(to: strip.contentOffset.x) + side
        guard lanes.indices.contains(next) else { return }
        tick.selectionChanged()
        show(lane: next)
        // With no animation the slide's own scroll has re-read the
        // edge already.
        if edge == nil, lanes.indices.contains(next + side) { armEdge(side, after: edgeRepeat) }
    }

    private func endHover() {
        edge?.timer.invalidate()
        edge = nil
        dragging = nil
        for lane in lanes {
            lane.lit = false
            lane.list.clearForeignHover()
        }
    }

    private func laneView(of list: DndTouchListView) -> LaneView? {
        lanes.first { $0.list === list }
    }

    private func sync(_ lane: LaneView) {
        guard let i = lanes.firstIndex(where: { $0 === lane }) else { return }
        data[i] = lane.data
    }

    public override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { endHover() }
    }
}

extension DndTouchBoardView: DndTouchListDataSource, DndTouchListDelegate, DndTouchListDragDelegate {
    public func dndTouchListMakeContent(_ list: DndTouchListView) -> UIView {
        dataSource?.dndTouchBoardMakeContent(self) ?? UIView()
    }

    public func dndTouchList(_ list: DndTouchListView, configure content: UIView, for key: String) {
        dataSource?.dndTouchBoard(self, configure: content, for: key)
    }

    /// A reorder within a lane.
    public func dndTouchList(_ list: DndTouchListView, didMove move: DndMove) {
        guard let lane = laneView(of: list) else { return }
        lane.data.keys = list.order
        sync(lane)
        delegate?.dndTouchBoard(self, didMove: move.keys, to: lane.data.id, before: move.before)
    }

    public func dndTouchList(_ list: DndTouchListView, didSelect keys: Set<String>) {}

    public func dndTouchListDidPullToRefresh(_ list: DndTouchListView) {
        delegate?.dndTouchBoardDidPullToRefresh(self)
    }

    public func dndTouchList(_ list: DndTouchListView, dragMovedTo point: CGPoint, keys: [String]) {
        guard let source = laneView(of: list) else { return }
        hover(source, at: list.convert(point, to: self))
    }

    public func dndTouchList(_ list: DndTouchListView, dragReleasedAt point: CGPoint, keys: [String]) -> DndTouchDrop? {
        guard let source = laneView(of: list),
              let target = lane(at: list.convert(point, to: self)), target !== source
        else { return nil }
        // Where the placeholder was, read before it is taken down.
        let slot = target.data.slots ? min(target.list.foreignHoverIndex ?? target.data.keys.count, target.data.keys.count) : 0
        let before = target.data.slots && slot < target.data.keys.count ? target.data.keys[slot] : nil
        let frame = list.convert(target.list.slotFrame(slot), from: target.list)
        let moving = Set(keys)
        return DndTouchDrop(frame: frame) { [weak self] in
            guard let self else { return }
            source.data.keys.removeAll { moving.contains($0) }
            target.data.keys.insert(contentsOf: keys, at: slot)
            sync(source)
            sync(target)
            source.take(source.data)
            target.count()
            target.list.takeForeign(order: target.data.keys, hiding: moving)
            delegate?.dndTouchBoard(self, didMove: keys, to: target.data.id, before: before)
        }
    }

    public func dndTouchListDragEnded(_ list: DndTouchListView) {
        endHover()
    }

    public func dndTouchListDragLanded(_ list: DndTouchListView) {
        for lane in lanes { lane.list.setHidden([]) }
    }
}

/// One lane: its name and count over its list of cards, running off
/// the foot of the board. Its ground is the board's `laneColor`
/// (clear unless the host says); a lane a drop would land in is
/// washed and outlined (`lit`).
private final class LaneView: UIView {
    static let headerHeight: CGFloat = 40

    var data: DndTouchLane
    let list = DndTouchListView()
    private let title = UILabel()
    private let number = UILabel()
    private let outline = UIView()

    /// A drop would land here: the lane is washed and outlined in the
    /// tint, as the Calendar's day under a lifted row.
    var lit = false {
        didSet {
            guard lit != oldValue else { return }
            outline.isHidden = !lit
        }
    }

    init(data: DndTouchLane) {
        self.data = data
        super.init(frame: .zero)
        layer.cornerRadius = 16
        layer.cornerCurve = .continuous
        layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        clipsToBounds = true
        title.font = .preferredFont(forTextStyle: .subheadline).withWeight(.semibold)
        title.adjustsFontForContentSizeCategory = true
        number.font = .monospacedDigitSystemFont(
            ofSize: UIFont.preferredFont(forTextStyle: .subheadline).pointSize, weight: .regular)
        number.textColor = .secondaryLabel
        addSubview(list)
        addSubview(title)
        addSubview(number)
        outline.isUserInteractionEnabled = false
        outline.isHidden = true
        outline.layer.cornerRadius = 16
        outline.layer.cornerCurve = .continuous
        outline.layer.maskedCorners = layer.maskedCorners
        outline.layer.borderWidth = 1.5
        addSubview(outline)
        tint()
        isAccessibilityElement = false
        title.accessibilityTraits = .header
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func paint(card: UIColor) {
        list.rowGroundColor = card
        list.cardColor = card
    }

    func take(_ next: DndTouchLane) {
        data = next
        list.model.config.reorder = next.slots
        list.setOrder(next.keys)
        count()
    }

    func count() {
        if title.text != data.title { title.text = data.title }
        let n = "\(data.keys.count)"
        if number.text != n { number.text = n }
        setNeedsLayout()
    }

    private func tint() {
        outline.layer.borderColor = tintColor.cgColor
        outline.backgroundColor = DndTouchLift.targetFill(tint: tintColor).withAlphaComponent(0.08)
    }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        tint()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let h = Self.headerHeight
        let numberSize = number.sizeThatFits(bounds.size)
        number.frame = CGRect(
            x: bounds.width - 16 - numberSize.width, y: 0, width: numberSize.width, height: h)
        title.frame = CGRect(x: 16, y: 0, width: max(number.frame.minX - 8 - 16, 0), height: h)
        list.frame = CGRect(x: 0, y: h, width: bounds.width, height: max(bounds.height - h, 0))
        outline.frame = bounds
    }
}

private extension UIFont {
    func withWeight(_ weight: UIFont.Weight) -> UIFont {
        let descriptor = fontDescriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: weight]])
        return UIFont(descriptor: descriptor, size: 0)
    }
}
#endif
