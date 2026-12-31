#if canImport(UIKit)
@_exported import MonoplanDndCore
import UIKit

/// Makes and fills the rows' content. A content view is made once and
/// reused for whichever row scrolls in.
@MainActor
public protocol DndTouchListDataSource: AnyObject {
    func dndTouchListMakeContent(_ list: DndTouchListView) -> UIView
    func dndTouchList(_ list: DndTouchListView, configure content: UIView, for key: String)
}

@MainActor
public protocol DndTouchListDelegate: AnyObject {
    /// Rows were dropped in a new place. The list's own order already
    /// has them there; the host persists the move and confirms with
    /// `setOrder`.
    func dndTouchList(_ list: DndTouchListView, didMove move: DndMove)
    /// The picked rows changed by the user's hand (a swipe or a tap).
    /// A pick while the list is not `selecting` is the host's cue to
    /// set it.
    func dndTouchList(_ list: DndTouchListView, didSelect keys: Set<String>)
    func dndTouchListDidPullToRefresh(_ list: DndTouchListView)
}

public extension DndTouchListDelegate {
    func dndTouchListDidPullToRefresh(_ list: DndTouchListView) {}
}

/// Where a drag let go on something that is not its own list (a board's
/// other lane) and was taken there.
public struct DndTouchDrop {
    /// Where the lifted rows are set down, in the dragging list's
    /// coordinates; nil: where they are.
    public var frame: CGRect?
    /// Moves the rows, once the list's own drag is over: the host
    /// gives the lists their new orders here.
    public var commit: () -> Void

    public init(frame: CGRect?, commit: @escaping () -> Void) {
        self.frame = frame
        self.commit = commit
    }
}

/// For a host with somewhere else a list's rows can be dropped (a
/// board's lanes). Every point is in the dragging list's coordinates.
@MainActor
public protocol DndTouchListDragDelegate: AnyObject {
    /// The lifted rows are under the finger at `point`: at the lift,
    /// on every move, and as the list scrolls under a finger at rest.
    func dndTouchList(_ list: DndTouchListView, dragMovedTo point: CGPoint, keys: [String])
    /// The finger let go at `point`. A drop the host takes; nil leaves
    /// it to the list (a reorder, or nothing). Nothing is to be moved
    /// before the drop's `commit` is called.
    func dndTouchList(_ list: DndTouchListView, dragReleasedAt point: CGPoint, keys: [String]) -> DndTouchDrop?
    /// The drag is over, however it ended (dropped, taken, called
    /// off): the lifted rows are on their way down.
    func dndTouchListDragEnded(_ list: DndTouchListView)
    /// The lifted rows have been set down and are gone.
    func dndTouchListDragLanded(_ list: DndTouchListView)
}

/// `MonoplanDnd`'s list for a finger (`spec/ios-dnd-plan.md`): the same
/// model (`DndListModel`), rows placed by frame in a `UIScrollView`,
/// and our own placeholder, row slide, drag stack and autoscroll. No
/// `UITableView`, no `UIDragInteraction`.
///
/// - A hold lifts the row (or, held on a picked row, all the picked
///   rows), and it follows the finger from there. There is no menu on
///   a hold: what is done to rows is done to picked rows.
/// - A short swipe to the left picks or unpicks the row.
/// - While `selecting`, a tap picks or unpicks.
public final class DndTouchListView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    public weak var dataSource: DndTouchListDataSource?
    public weak var delegate: DndTouchListDelegate?
    public weak var dragDelegate: DndTouchListDragDelegate?

    public let model: DndListModel
    public let scrollView = UIScrollView()

    /// How long a finger rests on a row before the row lifts.
    public var holdDuration: TimeInterval = 0.3 { didSet { hold.holdDuration = holdDuration } }
    /// How far a swipe goes before letting go picks the row.
    public var swipeThreshold: CGFloat = 28
    /// How much larger lifted rows are drawn, where the screen has room
    /// (`DndTouchDragStack.liftScale`).
    public var liftScale: CGFloat = 1.1
    /// The lifted rows' backing, under the selection's colour: what
    /// the page behind the list is painted in.
    public var cardColor: UIColor = .systemBackground
    /// The placeholder's fill.
    public var placeholderColor: UIColor = .tertiarySystemFill
    /// False in a harness: every change lands at once.
    public var animates = true
    /// False: no swipe picks a row (a board's lanes, which have no
    /// selecting).
    public var picks = true { didSet { swipe.isEnabled = picks } }
    /// The rows are cards: each stands on a ground of this colour, in
    /// the frame the selection's fill has. Nil for plain rows.
    public var rowGroundColor: UIColor? { didSet { render(slide: false) } }
    /// Room left at the list's foot for a bar floating over it, beyond
    /// the safe area's: the last row scrolls clear of the bar, and the
    /// scroll indicator stops above it.
    public var footClearance: CGFloat = 0 {
        didSet {
            guard footClearance != oldValue else { return }
            scrollView.contentInset.bottom = footClearance
            scrollView.verticalScrollIndicatorInsets.bottom = footClearance
        }
    }
    /// False: no pull to refresh.
    public var refreshes = true { didSet { scrollView.refreshControl = refreshes ? refresh : nil } }

    /// The list is in its selecting mode: every row shows its circle
    /// and a tap picks rather than going to the row's content.
    public private(set) var selecting = false

    /// The rows that head the ones after them (`setHeaders`): their
    /// places in the order, ascending, worked out again when the order
    /// or the keys change.
    private var headerTitles: [String: String] = [:]
    private var headerIndices: [Int]?
    private var headerBand: CGFloat = 0
    private var headerFoot: CGFloat = 0
    private var headerMargin: CGFloat = 0
    /// Holds the words of the header the top row is under, just below
    /// the page's bar and with no ground of its own: the bar's effect
    /// on the rows under it reaches down over this too
    /// (`UIScrollEdgeElementContainerInteraction`, which follows the
    /// label in it).
    private let pinBar = UIView()
    private let pinLabel = UILabel()
    private var pinnedKey: String?

    private var rows: [String: DndTouchRowView] = [:]
    private var pool: [DndTouchRowView] = []
    /// The placeholder for the live slot, and those fading out.
    private var shade: (slot: Int, view: UIView)?

    private lazy var hold = DndTouchHoldRecognizer(target: self, action: #selector(onHold))
    private lazy var swipe = UIPanGestureRecognizer(target: self, action: #selector(onSwipe))
    private lazy var tap = UITapGestureRecognizer(target: self, action: #selector(onTap))
    private let refresh = UIRefreshControl()

    private var stack: DndTouchDragStack?
    private var autoscroll = DndAutoscroll()
    private var link: CADisplayLink?
    private var lastTick: CFTimeInterval = 0
    /// A scroll that moves a whole viewport or more in one frame (the
    /// scroll indicator dragged down a long list) brings in no rows, as
    /// on the Mac (`DndListView.skipMounts`): they would be gone by the
    /// next, and the scroll waits for them. The window is blank for
    /// those frames and `fillLink` fills it on the first frame the
    /// scroll rests.
    private var skipMounts = false
    /// Rows in the window were left blank.
    private var backlog = false
    private var fillLink: CADisplayLink?
    private var lastScrollTop: CGFloat = 0
    private var scrolledAt: CFTimeInterval = 0
    /// Rows a drop is still flying to: mounted, not yet shown.
    private var landing: Set<String> = []
    /// Rows the host keeps out of sight (`setHidden`).
    private var kept: Set<String> = []
    /// The finger of the drag in flight, in this view's coordinates.
    private var finger = CGPoint.zero
    private var swiping: String?
    private let lift = UIImpactFeedbackGenerator(style: .medium)
    private let tick = UISelectionFeedbackGenerator()
    private var applyingSelection = false

    public init(config: DndConfig = DndConfig()) {
        model = DndListModel(config: config)
        super.init(frame: .zero)
        // The scroll view's own insets hold the bars; the model is
        // given what the rows alone come to.
        model.config.fillHeight = false
        scrollView.delegate = self
        scrollView.alwaysBounceVertical = true
        scrollView.backgroundColor = .clear
        addSubview(scrollView)
        pinBar.clipsToBounds = true
        pinBar.isHidden = true
        pinLabel.font = .preferredFont(forTextStyle: .body)
        pinLabel.adjustsFontForContentSizeCategory = true
        pinLabel.accessibilityTraits = .header
        pinBar.addSubview(pinLabel)
        addSubview(pinBar)
        if #available(iOS 26.0, *) {
            let edge = UIScrollEdgeElementContainerInteraction()
            edge.scrollView = scrollView
            edge.edge = .top
            pinBar.addInteraction(edge)
        } else {
            pinBar.backgroundColor = cardColor
        }

        refresh.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            delegate?.dndTouchListDidPullToRefresh(self)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.refresh.endRefreshing() }
        }, for: .valueChanged)
        scrollView.refreshControl = refresh

        hold.holdDuration = holdDuration
        hold.delegate = self
        addGestureRecognizer(hold)
        swipe.delegate = self
        addGestureRecognizer(swipe)
        tap.delegate = self
        tap.isEnabled = false
        addGestureRecognizer(tap)
        // A swipe is told from a scroll as it starts (`shouldBegin`),
        // and the scroll waits for that answer.
        scrollView.panGestureRecognizer.require(toFail: swipe)

        model.selection.onChange = { [weak self] in self?.selectionChanged() }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError() }

    // MARK: The host's side

    public var order: [String] { model.order }

    /// The rows, in order. Rows already shown keep their content: call
    /// `reloadContent` when what they say changed.
    public func setOrder(_ next: [String]) {
        guard next != model.order else { return }
        let wasDragging = model.isDragging
        model.setOrder(next)
        headerIndices = nil
        // None of the dragged rows is left: the model dropped the drag.
        if wasDragging, !model.isDragging { finishDrag(landOn: nil) }
        render(slide: false)
    }

    /// Fill every row on screen again.
    public func reloadContent() {
        for (key, row) in rows { dataSource?.dndTouchList(self, configure: row.content, for: key) }
    }

    /// Rows that head the ones after them: their words, by key. The
    /// foot of such a row, `band` high, is what it shows, its text
    /// `foot` above the row's end and `margin` in from the side. Once
    /// it reaches the bar the text joins it (`pinBar`) while its rows
    /// go by, until the next header pushes it out. For lists that
    /// neither drag nor pick: a header is a row like any other to the
    /// model.
    public func setHeaders(_ titles: [String: String], band: CGFloat, foot: CGFloat, margin: CGFloat) {
        guard titles != headerTitles || band != headerBand || foot != headerFoot || margin != headerMargin else { return }
        headerTitles = titles
        headerBand = band
        headerFoot = foot
        headerMargin = margin
        headerIndices = nil
        render(slide: false)
    }

    /// The header under the bar and what is left of its band, in the
    /// list's coordinates; nil when there is none. For a harness.
    public var pinnedHeader: (key: String, frame: CGRect)? {
        pinnedKey.map { ($0, pinBar.frame) }
    }

    private func placePin() {
        guard !headerTitles.isEmpty else {
            unpin()
            return
        }
        let indices = headerIndices ?? model.order.indices.filter { headerTitles[model.order[$0]] != nil }
        headerIndices = indices
        let h = model.config.itemHeight
        let top = scrollView.adjustedContentInset.top
        let edge = scrollView.contentOffset.y + top
        func bandTop(_ index: Int) -> CGFloat { CGFloat(index + 1) * h - headerBand }
        // The first header whose band is still below the edge.
        var low = 0, high = indices.count
        while low < high {
            let mid = (low + high) / 2
            if bandTop(indices[mid]) <= edge { low = mid + 1 } else { high = mid }
        }
        guard low > 0 else {
            unpin()
            return
        }
        let key = model.order[indices[low - 1]]
        // What the next header has left of the band: the bar's effect
        // ends where that header begins.
        let room = low < indices.count ? min(headerBand, max(0, bandTop(indices[low]) - edge)) : headerBand
        UIView.performWithoutAnimation {
            pinnedKey = key
            // The text is the bar's now: its row would show through.
            rows[key]?.alpha = 0
            let title = headerTitles[key]
            if pinLabel.text != title { pinLabel.text = title }
            pinBar.isHidden = false
            pinBar.frame = CGRect(x: 0, y: top, width: bounds.width, height: room)
            let line = pinLabel.font.lineHeight.rounded(.up)
            pinLabel.frame = CGRect(
                x: headerMargin, y: room - headerFoot - line,
                width: max(0, bounds.width - 2 * headerMargin), height: line)
        }
    }

    private func unpin() {
        guard pinnedKey != nil else { return }
        pinnedKey = nil
        pinBar.isHidden = true
    }

    public var selectedKeys: Set<String> { model.selection.selectedKeySet }

    public func setSelectedKeys(_ keys: Set<String>) {
        guard keys != model.selection.selectedKeySet else { return }
        applyingSelection = true
        model.selection.setSelectedKeys(model.order.filter { keys.contains($0) })
        applyingSelection = false
        render(slide: false)
    }

    public func setSelecting(_ on: Bool, animated: Bool = true) {
        guard on != selecting else { return }
        selecting = on
        tap.isEnabled = on
        let apply = { self.render(slide: false); self.layoutIfNeeded() }
        if animated, animates, window != nil {
            UIView.animate(withDuration: 0.25, delay: 0, options: .beginFromCurrentState, animations: apply)
        } else {
            apply()
        }
    }

    /// Every row's height: one for the whole list.
    public var itemHeight: CGFloat {
        get { model.config.itemHeight }
        set {
            guard newValue != model.config.itemHeight, newValue > 0 else { return }
            model.config.itemHeight = newValue
            render(slide: false)
        }
    }

    /// The row marked as the one asked for (`reveal(_:mark:)`), until
    /// the list is next touched.
    public private(set) var markedKey: String?

    /// Take the mark off the marked row.
    public func clearMark(animated: Bool = true) {
        guard markedKey != nil else { return }
        markedKey = nil
        if animated, animates, window != nil {
            UIView.animate(withDuration: 0.3, delay: 0, options: [.allowUserInteraction]) { self.render(slide: false) }
        } else {
            render(slide: false)
        }
    }

    /// Any finger on the list takes the mark off: a tap, a scroll, a
    /// hold. The list's own scroll to the row does not.
    public override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        if hit != nil, markedKey != nil, event?.type == .touches {
            DispatchQueue.main.async { [weak self] in self?.clearMark() }
        }
        // A finger on the pinned header scrolls, and taps nothing: not
        // the row that is under it.
        if let hit, hit.isDescendant(of: pinBar) { return scrollView }
        return hit
    }

    /// Scroll so `key`'s row is clear of the bars. False when the list
    /// has no such row. With `mark` the row is filled grey until the
    /// list is next touched: the row that was asked for.
    @discardableResult
    public func reveal(_ key: String, animated: Bool = true, mark: Bool = false) -> Bool {
        guard let index = model.order.firstIndex(of: key) else { return false }
        if mark, markedKey != key {
            markedKey = key
            setNeedsLayout()
        }
        layoutIfNeeded()
        let h = model.config.itemHeight
        let inset = scrollView.adjustedContentInset
        let top = CGFloat(index) * h
        let offset = scrollView.contentOffset.y
        var target: CGFloat?
        if top < offset + inset.top {
            target = top - inset.top
        } else if top + h > offset + scrollView.bounds.height - inset.bottom {
            target = top + h - scrollView.bounds.height + inset.bottom
        }
        if let target {
            let y = min(max(target, minOffset), max(maxOffset, minOffset))
            scrollView.setContentOffset(CGPoint(x: 0, y: y), animated: animated && animates && window != nil)
            // A jump stops here: its rows are not left for later.
            if !animated, backlog { render(slide: false) }
        }
        return true
    }

    // MARK: Layout

    public override func layoutSubviews() {
        super.layoutSubviews()
        if scrollView.frame != bounds { scrollView.frame = bounds }
        render(slide: false)
    }

    public override func tintColorDidChange() {
        super.tintColorDidChange()
        render(slide: false)
    }

    private var minOffset: CGFloat { -scrollView.adjustedContentInset.top }
    private var maxOffset: CGFloat {
        scrollView.contentSize.height + scrollView.adjustedContentInset.bottom - scrollView.bounds.height
    }

    private func syncViewport() {
        model.viewport = DndViewport(
            scrollTop: scrollView.contentOffset.y, width: bounds.width, height: bounds.height,
            topInset: scrollView.adjustedContentInset.top)
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        syncViewport()
        let dragging = model.isDragging || model.foreignHover != nil
        if dragging { model.scrolled() }
        let top = scrollView.contentOffset.y
        let fast = abs(top - lastScrollTop) >= bounds.height
        lastScrollTop = top
        scrolledAt = CACurrentMediaTime()
        // Nothing is skipped where nothing ticks to fill the rows in.
        skipMounts = fast && !dragging && animates && window != nil
        render(slide: dragging)
        skipMounts = false
        if model.isDragging { dragDelegate?.dndTouchList(self, dragMovedTo: finger, keys: model.drag?.keys ?? []) }
    }

    /// Draw the model: mount the rows in view, place them, and show the
    /// placeholder. With `slide`, a row already on screen moves to a
    /// new place over 0.15 s (rows stepping aside for a drag).
    private func render(slide: Bool) {
        guard bounds.width > 0 else { return }
        syncViewport()
        var state = model.renderState()
        let size = CGSize(width: bounds.width, height: state.contentHeight + model.config.trailerHeight)
        if scrollView.contentSize != size {
            // A list grown shorter than where it was scrolled to: the
            // scroll view moves, and draws, inside this assignment, and
            // what was read before it is out of date.
            let offset = scrollView.contentOffset.y
            scrollView.contentSize = size
            if scrollView.contentOffset.y != offset {
                syncViewport()
                state = model.renderState()
            }
        }

        // Rows out of the window go first, so the rows this pass brings
        // in reuse them. They stay in the scroll view, hidden: taking a
        // hosted row out and putting it back costs more than the scroll
        // has.
        let live = Set(state.items.map(\.key))
        for (key, row) in rows where !live.contains(key) {
            row.isHidden = true
            row.layer.removeAllAnimations()
            rows[key] = nil
            pool.append(row)
        }
        var skipped = false
        for item in state.items {
            if skipMounts, rows[item.key] == nil {
                skipped = true
                continue
            }
            let frame = CGRect(x: 0, y: item.top, width: bounds.width, height: item.height)
            if let row = rows[item.key] {
                if row.frame != frame {
                    if slide, animates, window != nil {
                        UIView.animate(
                            withDuration: 0.15, delay: 0,
                            options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]
                        ) { row.frame = frame }
                    } else {
                        row.frame = frame
                    }
                }
                apply(item, to: row)
            } else {
                let row = dequeue()
                row.key = item.key
                UIView.performWithoutAnimation {
                    row.frame = frame
                    row.setSwipe(0, armed: false)
                    dataSource?.dndTouchList(self, configure: row.content, for: item.key)
                    apply(item, to: row)
                    row.layoutIfNeeded()
                }
                rows[item.key] = row
            }
        }
        backlog = skipped
        if backlog { startFillLink() } else { stopFillLink() }
        placePlaceholder(slot: state.placeholderSlot)
        placePin()
    }

    private func apply(_ item: DndRenderItem, to row: DndTouchRowView) {
        row.fillGap = model.config.placeholderGap
        if row.groundColor != rowGroundColor { row.groundColor = rowGroundColor }
        row.set(
            selected: item.selected, first: item.selFirst, last: item.selLast, selecting: selecting,
            marked: item.key == markedKey)
        row.alpha = landing.contains(item.key) || kept.contains(item.key) ? 0 : 1
    }

    private func dequeue() -> DndTouchRowView {
        let row = pool.popLast()
            ?? DndTouchRowView(content: dataSource?.dndTouchListMakeContent(self) ?? UIView())
        if row.superview == nil { scrollView.addSubview(row) }
        row.isHidden = false
        return row
    }

    /// The placeholder marks the slot the rows would drop into. On a
    /// change of slot the old one fades out where it is and a new one
    /// fades in, as the Mac's and the web's do.
    private func placePlaceholder(slot: Int?) {
        if let shade, shade.slot == slot { return }
        let fade = animates && window != nil
        if let old = shade?.view {
            if fade {
                UIView.animate(withDuration: 0.15, animations: { old.alpha = 0 }) { _ in old.removeFromSuperview() }
            } else {
                old.removeFromSuperview()
            }
        }
        shade = nil
        guard let slot else { return }
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = placeholderColor
        view.layer.cornerRadius = DndTouchRowView.corner
        view.layer.cornerCurve = .continuous
        let inset = DndTouchRowView.fillInset
        view.frame = CGRect(
            x: inset, y: model.slotTop(slot), width: bounds.width - 2 * inset,
            height: model.config.itemHeight - model.config.placeholderGap)
        scrollView.insertSubview(view, at: 0)
        if fade {
            view.alpha = 0
            UIView.animate(withDuration: 0.15) { view.alpha = 1 }
        }
        shade = (slot, view)
    }

    /// The placeholder's frame in the list's own coordinates, nil when
    /// none shows. For a harness.
    public var placeholderFrame: CGRect? {
        shade.map { scrollView.convert($0.view.frame, to: self) }
    }

    /// The frames of the rows on screen, in the list's coordinates.
    public var rowFrames: [String: CGRect] {
        rows.mapValues { scrollView.convert($0.frame, to: self) }
    }

    /// Keep `keys`' rows out of sight (a drop from another list is
    /// still flying to them); an empty set shows every row again.
    public func setHidden(_ keys: Set<String>) {
        guard keys != kept else { return }
        kept = keys
        render(slide: false)
    }

    /// Where the row in slot `index` stands (or would), in the list's
    /// coordinates.
    public func slotFrame(_ index: Int) -> CGRect {
        let frame = CGRect(
            x: 0, y: model.slotTop(index), width: bounds.width,
            height: model.config.itemHeight - model.config.placeholderGap)
        return scrollView.convert(frame, to: self)
    }

    // MARK: Another list's drag

    /// Another list's drag is at `point` of this view: the rows part
    /// at the slot it would land in, which is returned, and the list
    /// scrolls when the point is near its top or foot. Nil off the
    /// list. `probeDy` is the dragging list's (`model.drag?.probeDy`).
    @discardableResult
    public func setForeignHover(at point: CGPoint, probeDy: CGFloat) -> Int? {
        syncViewport()
        let before = model.foreignHover?.index
        let slot = model.setForeignHover(pointer: point, probeDy: probeDy)
        if slot != nil {
            autoscroll.update(pointer: point, viewport: autoscrollViewport)
            startLink()
        } else {
            autoscroll.stop()
            if !model.isDragging { stopLink() }
        }
        if slot != before {
            if slot != nil, before != nil { tick.selectionChanged() }
            render(slide: true)
        }
        return slot
    }

    public func clearForeignHover() {
        guard model.foreignHover != nil else { return }
        model.clearForeignHover()
        if !model.isDragging {
            autoscroll.stop()
            stopLink()
        }
        render(slide: true)
    }

    public var foreignHoverIndex: Int? { model.foreignHover?.index }

    /// Another list's drag was dropped here: `next` is the order with
    /// its rows in, at the slot that stood open for them when there
    /// was one (the rows already there then stay where they are).
    /// `keys`' rows are kept out of sight, as `setHidden`, while the
    /// lifted rows fly to them.
    public func takeForeign(order next: [String], hiding keys: Set<String>) {
        let parted = model.foreignHover != nil
        model.clearForeignHover()
        if !model.isDragging {
            autoscroll.stop()
            stopLink()
        }
        kept = keys
        model.setOrder(next)
        render(slide: !parted)
    }

    /// The lifted stack's frame (unscaled) in the list's coordinates.
    public var stackFrame: CGRect? {
        stack.map { convert($0.stackFrame, from: $0).insetBy(dx: -DndTouchRowView.fillInset, dy: 0) }
    }

    // MARK: Rows under a point

    /// The row at a point of this view.
    public func key(at point: CGPoint) -> String? {
        let p = convert(point, to: scrollView)
        return rows.first { $0.value.frame.contains(p) }?.key
    }

    // MARK: Selection

    private func selectionChanged() {
        guard !applyingSelection else { return }
        render(slide: false)
        delegate?.dndTouchList(self, didSelect: model.selection.selectedKeySet)
    }

    /// Pick or unpick a row, as a swipe or a tap does.
    public func toggle(_ key: String) {
        guard model.order.contains(key), !model.isDragging else { return }
        tick.selectionChanged()
        model.selection.toggle(key)
    }

    @objc private func onTap(_ g: UITapGestureRecognizer) {
        guard selecting, let key = key(at: g.location(in: self)) else { return }
        toggle(key)
    }

    // MARK: Swipe to pick

    public override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if g === swipe {
            // Leftwards and mostly sideways, on a row. Rightwards is
            // the page's back swipe; anything steeper is a scroll.
            let v = swipe.velocity(in: self)
            guard picks, !model.isDragging, v.x < 0, abs(v.x) > 1.5 * abs(v.y) else { return false }
            return key(at: g.location(in: self)) != nil
        }
        if g === hold {
            return model.config.drag && !model.isDragging && swiping == nil && key(at: hold.startPoint) != nil
        }
        return super.gestureRecognizerShouldBegin(g)
    }

    @objc private func onSwipe(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            swipeBegan(at: g.location(in: self))
        case .changed:
            swipeMoved(by: g.translation(in: self).x)
        case .ended:
            swipeEnded(cancelled: false)
        case .cancelled, .failed:
            swipeEnded(cancelled: true)
        default:
            break
        }
    }

    public func swipeBegan(at point: CGPoint) {
        swiping = key(at: point)
        tick.prepare()
    }

    /// `dx` is the finger's travel since the swipe began, negative to
    /// the left. The row follows it to the threshold and a quarter as
    /// fast past it.
    public func swipeMoved(by dx: CGFloat) {
        guard let key = swiping, let row = rows[key] else { return }
        let pull = max(-dx, 0)
        let armed = pull >= swipeThreshold
        let shown = armed ? swipeThreshold + (pull - swipeThreshold) * 0.25 : pull
        if armed != (row.swipe <= -swipeThreshold) { tick.selectionChanged() }
        row.setSwipe(-shown, armed: armed)
    }

    public func swipeEnded(cancelled: Bool) {
        guard let key = swiping else { return }
        swiping = nil
        let row = rows[key]
        let picked = !cancelled && (row?.swipe ?? 0) <= -swipeThreshold
        if picked {
            // The pick itself, with no second tick: the swipe gave it.
            model.selection.toggle(key)
        }
        guard let row else { return }
        if animates, window != nil {
            UIView.animate(
                withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0,
                options: .beginFromCurrentState
            ) { row.setSwipe(0, armed: false) }
        } else {
            row.setSwipe(0, armed: false)
        }
    }

    // MARK: Hold and drag

    @objc private func onHold(_ g: DndTouchHoldRecognizer) {
        let point = g.location(in: self)
        switch g.state {
        case .began:
            holdBegan(at: g.startPoint)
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

    /// A finger has rested on a row for `holdDuration`: the row lifts
    /// where it is.
    public func holdBegan(at point: CGPoint) {
        guard model.config.drag, !model.isDragging, let key = key(at: point) else { return }
        beginDrag(key: key, from: point, at: point)
    }

    /// The finger moved: the lifted row follows it.
    public func holdMoved(to point: CGPoint) {
        guard model.isDragging else { return }
        dragMoved(to: point)
    }

    public func holdEnded(cancelled: Bool) {
        guard model.isDragging else { return }
        let grab = model.drag?.grabKey
        if cancelled {
            model.cancelDrag()
            finishDrag(landOn: grab)
            return
        }
        // Somewhere that is not this list may take the rows.
        if let drop = dragDelegate?.dndTouchList(self, dragReleasedAt: finger, keys: model.drag?.keys ?? []) {
            _ = model.endDrag(consumed: true)
            drop.commit()
            finishDrag(landOn: nil, at: drop.frame)
            return
        }
        let move = model.endDrag()
        finishDrag(landOn: grab)
        if let move { delegate?.dndTouchList(self, didMove: move) }
    }

    /// What is under a finger at rest has moved by something other
    /// than this list's own scrolling (the board slid sideways): the
    /// drag is read again where the finger now is in this view.
    public func dragShifted(to point: CGPoint) {
        guard model.isDragging else { return }
        dragMoved(to: point, follow: false)
    }

    /// The rows the drag in flight took out of the list.
    private var dragged: Set<String> = []

    private func beginDrag(key: String, from origin: CGPoint, at point: CGPoint) {
        syncViewport()
        // A picked row carries every picked row; any other goes alone.
        let picked = model.selection.selectedKeys
        let keys = picked.contains(key) ? picked : [key]

        // The pictures are taken before the rows leave the list.
        let host: UIView = window ?? self
        let overlay = DndTouchDragStack(frame: host.bounds)
        overlay.tintColor = tintColor
        overlay.liftScale = liftScale
        func card(_ k: String) -> DndTouchDragStack.Card? {
            guard let row = rows[k] else { return nil }
            let inset = DndTouchRowView.fillInset
            var frame = scrollView.convert(row.frame, to: host).insetBy(dx: inset, dy: 0)
            frame.size.height -= model.config.placeholderGap
            return DndTouchDragStack.Card(view: picture(of: row), frame: frame, inset: inset)
        }
        guard let lead = card(key) else { return }
        let others = keys.filter { $0 != key }.compactMap(card)

        guard model.beginDrag(keys: keys, grabKey: key, from: origin, at: point) else { return }
        dragged = Set(model.drag?.keys ?? keys)

        // From here the touch is the drag's alone. The recogniser's
        // beginning has called the others off; the scroll is told
        // again, for a drag begun without one (a harness).
        scrollView.panGestureRecognizer.isEnabled = false
        scrollView.panGestureRecognizer.isEnabled = true

        host.addSubview(overlay)
        overlay.lift(
            lead: lead, others: others, count: model.drag?.keys.count ?? keys.count,
            touch: convert(origin, to: host), cardColor: cardColor, animated: animates && window != nil)
        stack = overlay
        lift.impactOccurred()
        tick.prepare()

        autoscroll = DndAutoscroll(buffer: model.config.autoscrollBuffer, confine: model.config.confineAutoscroll)
        startLink()
        dragMoved(to: point)
    }

    private func picture(of row: DndTouchRowView) -> UIView {
        // A row drawn without the selection's fill: the card has its own.
        if window != nil, let snap = row.content.snapshotView(afterScreenUpdates: false) {
            snap.autoresizingMask = []
            return snap
        }
        let image = UIGraphicsImageRenderer(bounds: row.content.bounds).image { row.content.layer.render(in: $0.cgContext) }
        let view = UIImageView(image: image)
        view.contentMode = .left
        return view
    }

    private func dragMoved(to point: CGPoint, follow: Bool = true) {
        finger = point
        let before = model.drag?.hoverIndex
        _ = model.pointerDragged(to: point)
        if follow, let stack { stack.follow(convert(point, to: stack)) }
        autoscroll.update(pointer: point, viewport: autoscrollViewport)
        if model.drag?.hoverIndex != before, before != nil { tick.selectionChanged() }
        render(slide: true)
        dragDelegate?.dndTouchList(self, dragMovedTo: point, keys: model.drag?.keys ?? [])
    }

    /// The viewport the edge zones are measured in: clear of the bars
    /// at the foot as well as the top.
    private var autoscrollViewport: DndViewport {
        var v = model.viewport
        v.height -= scrollView.adjustedContentInset.bottom
        return v
    }

    /// The drag is over in the model: land the stack on `key`'s row (as
    /// the order now has it) and show the rows again.
    private func finishDrag(landOn key: String?, at frame: CGRect? = nil) {
        stopLink()
        autoscroll.stop()
        dragDelegate?.dndTouchListDragEnded(self)
        guard let stack else {
            render(slide: false)
            dragDelegate?.dndTouchListDragLanded(self)
            return
        }
        self.stack = nil
        landing = dragged
        dragged = []
        render(slide: true)
        var target = frame.map { convert($0, to: stack) }
        if let key, let index = model.order.firstIndex(of: key) {
            let h = model.config.itemHeight
            let frame = CGRect(x: 0, y: CGFloat(index) * h, width: bounds.width, height: h - model.config.placeholderGap)
            target = scrollView.convert(frame, to: stack)
        }
        stack.land(on: target, animated: animates && window != nil) { [weak self] in
            guard let self else { return }
            landing = []
            render(slide: false)
            dragDelegate?.dndTouchListDragLanded(self)
        }
    }

    // MARK: Autoscroll

    private final class LinkTarget {
        weak var list: DndTouchListView?
        @objc func fire(_ link: CADisplayLink) { list?.linkFired(link) }
        @objc func fill(_ link: CADisplayLink) { list?.fill() }
    }

    private func startLink() {
        guard link == nil, window != nil else { return }
        let target = LinkTarget()
        target.list = self
        let l = CADisplayLink(target: target, selector: #selector(LinkTarget.fire))
        l.add(to: .main, forMode: .common)
        lastTick = 0
        link = l
    }

    private func stopLink() {
        link?.invalidate()
        link = nil
    }

    private func startFillLink() {
        guard fillLink == nil, window != nil else { return }
        let target = LinkTarget()
        target.list = self
        let l = CADisplayLink(target: target, selector: #selector(LinkTarget.fill))
        l.add(to: .main, forMode: .common)
        fillLink = l
    }

    private func stopFillLink() {
        fillLink?.invalidate()
        fillLink = nil
    }

    /// Bring in the rows a fast scroll left blank, once a frame has
    /// gone by without the scroll moving.
    private func fill() {
        guard backlog, CACurrentMediaTime() - scrolledAt > 0.012 else { return }
        render(slide: false)
    }

    private func linkFired(_ link: CADisplayLink) {
        let dt = lastTick == 0 ? link.duration : link.timestamp - lastTick
        lastTick = link.timestamp
        step(dt: min(dt, 0.1))
    }

    /// Advance the drag's autoscroll by `dt`. The display link's, and a
    /// harness's.
    public func step(dt: TimeInterval) {
        guard model.isDragging || model.foreignHover != nil else { return }
        let delta = autoscroll.step(dt: dt)
        guard delta != 0 else { return }
        let y = min(max(scrollView.contentOffset.y + delta, minOffset), max(maxOffset, minOffset))
        guard y != scrollView.contentOffset.y else { return }
        // `scrollViewDidScroll` re-reads the slot and draws.
        scrollView.contentOffset.y = y
    }

    /// False for a list that is not its page's scrolling content: the
    /// page's bars are then left to whatever is.
    public var tracksBars = true

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, backlog { render(slide: false) }
        guard tracksBars, window != nil else { return }
        // The page's bars follow this list's scrolling (their
        // backgrounds come in as rows go under them). UIKit looks for
        // the scroll view at the top of the page's views, where ours
        // is not: the page is told.
        var next = self.next
        while let responder = next, !(responder is UIViewController) { next = responder.next }
        (next as? UIViewController)?.setContentScrollView(scrollView, for: [.top, .bottom])
    }

    public override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { stopFillLink() }
        if newWindow == nil, model.isDragging {
            model.cancelDrag()
            finishDrag(landOn: nil)
        }
    }
}
#endif
