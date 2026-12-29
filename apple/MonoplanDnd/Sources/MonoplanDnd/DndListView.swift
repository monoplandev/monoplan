#if canImport(AppKit)
import AppKit
import MonoplanDndCore

/// Supplies the rows' content. Content views are pooled: one is made
/// per visible row, then re-configured as rows scroll through.
public protocol DndListDataSource: AnyObject {
    func dndListMakeRowContent(_ list: DndListView) -> NSView
    func dndList(_ list: DndListView, configure content: NSView, key: String, state: DndRowState)
}

public protocol DndListDelegate: AnyObject {
    /// The user reordered: `keys` (list order) now sit directly above
    /// `before` (nil: at the end). The list already shows the new order;
    /// persist it, and call `setOrder` if the truth differs.
    func dndList(_ list: DndListView, didMove keys: [String], before: String?)
    /// The same with the whole move: under a depth policy a drag's
    /// carries the drop's `depth`. By default it calls the one above.
    func dndList(_ list: DndListView, didMove move: DndMove)
    func dndListSelectionDidChange(_ list: DndListView)
    func dndList(_ list: DndListView, didDoubleClick key: String)
    func dndList(_ list: DndListView, menuFor keys: [String]) -> NSMenu?
    /// A plain ↓ with nowhere further to go. True: the host took the
    /// keyboard on (to a capture row, say).
    func dndListNavigatePastEnd(_ list: DndListView) -> Bool

    // A drag, for drop targets outside the list (the sidebar). Points
    // are in the window's coordinates. The web's `primavera-dnd-drag*`.
    func dndList(_ list: DndListView, dragDidBegin keys: [String])
    func dndList(_ list: DndListView, dragDidMoveTo windowPoint: NSPoint, keys: [String])
    /// The button came up. True: a foreign target took the rows, and the
    /// list must not reorder.
    func dndList(_ list: DndListView, dragWillEndAt windowPoint: NSPoint, keys: [String]) -> Bool
    /// The drag is over, however it ended (dropped, consumed, cancelled).
    func dndListDragDidEnd(_ list: DndListView)
}

public extension DndListDelegate {
    func dndList(_ list: DndListView, didMove keys: [String], before: String?) {}
    func dndList(_ list: DndListView, didMove move: DndMove) {
        dndList(list, didMove: move.keys, before: move.before)
    }
    func dndListSelectionDidChange(_ list: DndListView) {}
    func dndList(_ list: DndListView, didDoubleClick key: String) {}
    func dndList(_ list: DndListView, menuFor keys: [String]) -> NSMenu? { nil }
    func dndListNavigatePastEnd(_ list: DndListView) -> Bool { false }
    func dndList(_ list: DndListView, dragDidBegin keys: [String]) {}
    func dndList(_ list: DndListView, dragDidMoveTo windowPoint: NSPoint, keys: [String]) {}
    func dndList(_ list: DndListView, dragWillEndAt windowPoint: NSPoint, keys: [String]) -> Bool { false }
    func dndListDragDidEnd(_ list: DndListView) {}
}

/// The web's `<Dnd>` on AppKit: a virtualised, multi-select, reorderable
/// list of fixed-height rows. Same structure as the web component:
///
///     DndListView            host: positioning context
///     ├── placeholder shades the drop slot, behind the scroll view
///     └── NSScrollView       parent: the scroll viewport
///         └── DndDocument    the listbox under `topPadding` of nothing
///             └── DndListbox     listbox: as tall as the whole list
///                 ├── DndRowView option: one per row in view, frame-positioned
///                 └── DndTrailerSlot the host's view after the last row, if any
///
/// Behaviour lives in `DndListModel`; this view turns events into model
/// input, then lays the rows out from `renderState()`.
public final class DndListView: NSView {
    /// The web's `transition: top 0.15s ease`.
    static let moveDuration: CFTimeInterval = 0.15
    /// A placeholder shade's fade into or out of a slot (the web's
    /// `FADE_MS`).
    static let placeholderFadeDuration: CFTimeInterval = 0.2

    public let model: DndListModel
    public weak var dataSource: DndListDataSource?
    public weak var delegate: DndListDelegate?

    public let scrollView: NSScrollView = DndScrollView()
    private let listbox = DndListbox()
    private let document = DndDocument()
    /// Placeholder shades: the live one marks the drop slot, the rest
    /// are fading out of slots the pointer left (or idle, for reuse).
    private var shades: [DndPlaceholderShade] = []
    private var liveShade: DndPlaceholderShade?

    private var trailerSlot: DndTrailerSlot?
    private var mounted: [String: DndRowView] = [:]
    private var pool: [DndRowView] = []

    private var overlay: DndDragOverlay?
    private var autoscroll: DndAutoscroll
    /// Where the smooth scroll is heading; nil at rest.
    private var scrollTarget: CGFloat?
    /// The row a list not laid out yet is to open on (`scrollToKey`).
    private var openingKey: String?
    /// `openingKey` is to be let go of shortly.
    private var openingSettles = false
    private var link: CADisplayLink?
    private var lastTick: CFTimeInterval = 0
    private var escapeMonitor: Any?
    private var isRendering = false
    private var needsRerender = false
    private var emphasized = false

    /// Lets the enclosing view show keyboard focus even when there are no rows.
    public var onFocusChange: ((Bool) -> Void)?
    /// A key the list has no action for, before it goes on up the
    /// responder chain: true when the host took it (a list's N).
    public var unhandledKey: ((NSEvent) -> Bool)?
    private var restInset: CGFloat = 0
    /// A scroll that moves a whole viewport or more in one frame brings
    /// in no rows: they would be gone by the next, and bringing a row
    /// in costs its layout, its drawing and its layers' commit, all on
    /// the main thread, where the scroll waits for them. The window is
    /// blank for those frames and the ticker fills it (`fill`) on the
    /// first frame the scroll does not move that far. Only a scroll
    /// skips; any other render (rows changed, a selection) brings in
    /// every row.
    private var skipMounts = false
    /// Rows in the window were left blank: the ticker fills them in.
    private var backlog = false
    private var lastScrollTop: CGFloat = 0
    /// When the scroll last moved, for `fill` to stay out of that frame.
    private var scrolledAt: CFTimeInterval = 0
    /// `MONOPLAN_TIMING=1` (`DndScrollTiming`); nil otherwise.
    private let timing = DndScrollTiming.enabled ? DndScrollTiming() : nil
    private var timedMounts = 0
    private var timedConfigure: CFTimeInterval = 0

    /// False: nothing ticks by itself; the caller advances time with
    /// `step(dt:)` (the scripted harness).
    public var drivesFrames = true
    /// The count badge's text for a drag of `n` rows (n > 1).
    public var badgeText: (Int) -> String = { "\($0)" }
    public var selectionRadius: CGFloat = 4
    /// The selection's and the placeholder's margin from the list's
    /// left and right edges (an inset list).
    public var selectionInset: CGFloat = 0
    /// Blank space over the first row that scrolls with the rows: the
    /// list rests with it showing, under whatever is over the list (a
    /// toolbar, whose edge stays where it is). To the model it is more
    /// top inset: its `scrollTop` is 0 with the first row at the
    /// viewport's top, wherever the padding has gone.
    public var topPadding: CGFloat = 0 {
        didSet {
            guard topPadding != oldValue else { return }
            listbox.setFrameOrigin(NSPoint(x: 0, y: topPadding))
            needsLayout = true
        }
    }
    public var selectionColor: NSColor = .selectedContentBackgroundColor
    public var dormantSelectionColor: NSColor = .unemphasizedSelectedContentBackgroundColor
    /// A hairline round the selection, focused and not; nil for none.
    public var selectionBorderColor: NSColor?
    public var dormantSelectionBorderColor: NSColor?
    /// The appearance a row draws under, content and all, while its
    /// selection is the emphasized one and the list is a light one;
    /// nil for the list's own.
    public var lightSelectionAppearance: NSAppearance? { didSet { needsLayout = true } }
    /// The same in a dark list, for a selection pale enough to want
    /// dark inks on it.
    public var darkSelectionAppearance: NSAppearance? { didSet { needsLayout = true } }
    public var placeholderColor: NSColor = .quaternaryLabelColor { didSet { needsLayout = true } }
    /// The outline round the row a context menu is open for, when it
    /// is outside the selection.
    public var menuOutlineColor: NSColor = .controlAccentColor { didSet { needsLayout = true } }
    /// The faint wash under that outline, at `menuWashAlpha`; nil for none.
    public var menuWashColor: NSColor? { didSet { needsLayout = true } }
    public var menuWashAlpha: CGFloat = 0.1 { didSet { needsLayout = true } }
    /// True: a right-click on a selected row acts on the selection (the
    /// host's `menuFor` is given it), so that row is not outlined and
    /// the selection stays live while the menu is up. False: the menu
    /// is the clicked row's alone, and it is outlined, selected or not.
    public var menuActsOnSelection = true { didSet { needsLayout = true } }
    /// The row a context menu is open for, outlined until it closes.
    private var menuTargetKey: String?
    private var menuCloseObserver: NSObjectProtocol?
    /// The count on a drag of several rows: the pill and its text.
    public var badgeColor: NSColor = .controlAccentColor
    public var badgeTextColor: NSColor = .white
    /// The shadow under the drag stack.
    public var dragShadow: [DndShadow] = DndShadow.standard
    /// Painted under each row of the drag stack (rows are often clear).
    public var dragBackgroundColor: NSColor = .windowBackgroundColor
    /// False: the list never scrolls itself. Its host sizes it to every
    /// row (a block of rows inside another scrolling view, as the Mac
    /// sidebar's lists): the wheel goes on to the view around it, there
    /// is no scroller, and no toolbar inset is taken.
    public var scrolls = true {
        didSet {
            guard scrolls != oldValue else { return }
            (scrollView as? DndScrollView)?.scrolls = scrolls
            scrollView.hasVerticalScroller = scrolls
            scrollView.automaticallyAdjustsContentInsets = scrolls
            if !scrolls { scrollView.contentInsets = NSEdgeInsetsZero }
            needsLayout = true
        }
    }

    /// Depth from the gap (`MonoplanDndCore`'s `DndDepthPolicy`, the
    /// web's "Depth policy"): a parent's shown children ride in its
    /// drag, the placeholder is indented by the drop's clamped depth,
    /// the stack runs on rails (its x eased to the list's left plus
    /// depth × indent, its right edge fixed), the drop carries its
    /// depth and only leaving the list above or below loses it. The
    /// rows' content indents itself by `DndRowState.depth`.
    public var depthPolicy: DndDepthPolicy? {
        get { model.depthPolicy }
        set { model.depthPolicy = newValue }
    }
    /// Under a depth policy, outline the row a nesting drop would go
    /// under, as a right-clicked row is (1.5 pt, no wash).
    public var outlinesDropGroupHead = false { didSet { needsLayout = true } }

    /// Whether the list takes the keyboard, on a click or by Tab.
    /// Off, it still selects and drags, but its keys (arrows, ⌘↑ /
    /// ⌘↓, ⌘A) never reach it.
    public var takesFocus = true

    public override var isFlipped: Bool { true }
    public override var acceptsFirstResponder: Bool { takesFocus }

    public init(config: DndConfig = DndConfig()) {
        model = DndListModel(config: config)
        autoscroll = DndAutoscroll(buffer: config.autoscrollBuffer, confine: config.confineAutoscroll)
        super.init(frame: .zero)
        wantsLayer = true

        listbox.owner = self
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        document.addSubview(listbox)
        scrollView.documentView = document
        scrollView.frame = bounds
        scrollView.autoresizingMask = [.width, .height]
        scrollView.contentView.postsBoundsChangedNotifications = true
        addSubview(scrollView)

        let center = NotificationCenter.default
        center.addObserver(
            self, selector: #selector(clipBoundsChanged),
            name: NSView.boundsDidChangeNotification, object: scrollView.contentView
        )
        center.addObserver(
            self, selector: #selector(userScrolled),
            name: NSScrollView.willStartLiveScrollNotification, object: scrollView
        )
        model.selection.onChange = { [weak self] in
            guard let self else { return }
            self.delegate?.dndListSelectionDidChange(self)
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        link?.invalidate()
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
    }

    // MARK: Host API

    public var order: [String] { model.order }
    public var selectedKeys: [String] { model.selection.selectedKeys }

    /// Take the host's order (an external change, or the confirmed
    /// result of a move). Rows already on screen slide to their places.
    public func setOrder(_ order: [String], animated: Bool = true) {
        model.setOrder(order)
        if !model.isDragging, overlay != nil { finishDrag() }
        render(animated: animated)
    }

    /// Re-configure rows whose content changed (nil: every mounted row).
    public func reloadRows(_ keys: [String]? = nil) {
        for (key, row) in mounted where keys?.contains(key) ?? true {
            if let state = row.state {
                dataSource?.dndList(self, configure: row.content, key: key, state: state)
            }
        }
    }

    /// The view in the slot directly after the last row, inside the
    /// scrolled content (the web's `trailer`: the app's "new item" row).
    public var trailer: NSView? { trailerSlot?.content }

    /// Put `view` in the trailer slot, `height` tall (nil: a row's
    /// height), directly above the row `above` (nil: after the last
    /// row; `DndConfig.trailerAbove`); nil takes the slot away. The
    /// view's presses are its own, and one it does not handle is a
    /// click on blank space. With a trailer after the last row,
    /// `dndListNavigatePastEnd` is where ↓ hands on to it. `render`
    /// false leaves the layout to the host's next render (an order it
    /// is about to take, which the trailer changes with).
    public func setTrailer(_ view: NSView?, height: CGFloat? = nil, above: String? = nil, render: Bool = true) {
        let height = view == nil ? 0 : height ?? model.config.itemHeight
        let above = view == nil ? nil : above
        guard view !== trailer || height != model.config.trailerHeight || above != model.config.trailerAbove
        else { return }
        if view !== trailer {
            trailerSlot?.removeFromSuperview()
            trailerSlot = view.map { DndTrailerSlot(content: $0) }
            if let trailerSlot { listbox.addSubview(trailerSlot) }
        }
        model.config.trailerHeight = height
        model.config.trailerAbove = above
        if render { self.render(animated: false) }
    }

    /// Scroll the trailer into view (the host has put the keyboard in it).
    public func scrollToTrailer() {
        syncViewport()
        guard let offset = model.scrollOffsetToRevealTrailer() else { return }
        scrollTarget = offset
        updateTicker()
    }

    /// To the rest position, at once.
    public func scrollToTop() {
        scrollTarget = nil
        openingKey = nil
        setScrollTop(-topInset)
    }

    /// Bring a row into view, smoothly or (`animated` false) at once.
    /// A list just made has no size or window to work it out by: it
    /// opens on the row, once it is laid out.
    public func scrollToKey(_ key: String, animated: Bool = true) {
        guard window != nil, scrollView.contentView.bounds.height > 0 else {
            scrollTarget = nil
            openingKey = key
            return
        }
        openingKey = nil
        reveal(key, animated: animated)
    }

    private func reveal(_ key: String, animated: Bool) {
        syncViewport()
        guard let offset = model.scrollOffset(toReveal: key) else { return }
        guard animated else {
            scrollTarget = nil
            setScrollTop(offset)
            // It stops here: the rows are not left for the next frame.
            if backlog { scrollRender(skipping: false) }
            return
        }
        scrollTarget = offset
        updateTicker()
    }

    /// Every layout puts the row in view until the pane has settled
    /// (its height and the toolbar's inset come over several) or the
    /// user scrolls.
    private func openOnKey() {
        guard let key = openingKey, window != nil, scrollView.contentView.bounds.height > 0 else { return }
        reveal(key, animated: false)
        guard !openingSettles else { return }
        openingSettles = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.openingKey = nil
            self?.openingSettles = false
        }
    }

    // MARK: Layout

    public override func layout() {
        super.layout()
        settleInset()
        render(animated: false)
        openOnKey()
    }

    /// The top inset (a toolbar over the list) arrives after the first
    /// layout: a list still at its old rest position follows it.
    private func settleInset() {
        let inset = topInset
        guard inset != restInset else { return }
        let atRest = abs(scrollTop + restInset) < 0.5
        restInset = inset
        if atRest { setScrollTop(-inset) }
        if openingKey != nil { needsLayout = true }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // SwiftUI may size a new list before it is in the window, and
        // then has no reason to lay it out again.
        if openingKey != nil { needsLayout = true }
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let window {
            center.addObserver(self, selector: #selector(focusChanged), name: NSWindow.didBecomeKeyNotification, object: window)
            center.addObserver(self, selector: #selector(focusChanged), name: NSWindow.didResignKeyNotification, object: window)
        } else {
            abortDrag()
        }
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        for row in mounted.values { row.syncAppearance() }
        needsLayout = true
    }

    /// The model's scroll position: the clip's, less the padding the
    /// listbox sits under.
    private var scrollTop: CGFloat { scrollView.contentView.bounds.origin.y - topPadding }

    /// What is over the first row at rest: the scroll view's inset (a
    /// toolbar) and the padding.
    private var topInset: CGFloat { scrollView.contentInsets.top + topPadding }

    private func setScrollTop(_ y: CGFloat) {
        let clip = scrollView.contentView
        let minY = -topInset
        let maxY = max(minY, listbox.frame.height - clip.bounds.height)
        let clamped = min(max(y, minY), maxY)
        guard clamped != scrollTop else { return }
        clip.scroll(to: NSPoint(x: 0, y: clamped + topPadding))
        scrollView.reflectScrolledClipView(clip)
    }

    private func syncViewport() {
        let clip = scrollView.contentView.bounds
        model.viewport = DndViewport(
            scrollTop: clip.origin.y - topPadding, width: clip.width, height: clip.height,
            topInset: topInset
        )
    }

    @objc private func clipBoundsChanged() {
        settleInset()
        syncViewport()
        // Autoscroll and the wheel move the content under a still
        // pointer: the hover slot follows.
        model.scrolled()
        let top = scrollTop
        let moved = top - lastScrollTop
        lastScrollTop = top
        scrolledAt = CACurrentMediaTime()
        let fast = abs(moved) >= scrollView.contentView.bounds.height
        scrollRender(skipping: fast)
    }

    /// A scroll's render. Nothing is skipped where nothing ticks to
    /// fill the rows in later (the scripted harness, a list in no
    /// window).
    private func scrollRender(skipping: Bool) {
        skipMounts = skipping && drivesFrames && window != nil
        defer {
            skipMounts = false
            updateTicker()
        }
        guard let timing else {
            render()
            return
        }
        timedMounts = 0
        timedConfigure = 0
        let start = CACurrentMediaTime()
        render()
        timing.tick(render: CACurrentMediaTime() - start, configure: timedConfigure, mounts: timedMounts)
    }

    /// The ticker's turn at the rows a fast scroll left blank, once a
    /// frame has gone by without the scroll moving.
    private func fill() {
        guard backlog, CACurrentMediaTime() - scrolledAt > 0.012 else { return }
        scrollRender(skipping: false)
    }

    @objc private func userScrolled() {
        scrollTarget = nil
        openingKey = nil
    }

    /// Lay the rows, the placeholder and the listbox out from the model.
    /// Rows that were already mounted slide to a new `top`; rows mounted
    /// by this pass appear in place.
    public func render(animated: Bool = true) {
        if isRendering {
            needsRerender = true
            return
        }
        isRendering = true
        defer {
            isRendering = false
            if needsRerender {
                needsRerender = false
                render(animated: animated)
            }
        }

        syncViewport()
        let state = model.renderState()
        let width = scrollView.contentView.bounds.width
        let size = NSSize(width: width, height: state.listHeight)
        if listbox.frame.size != size {
            // May clamp the scroll position (the list collapses when a
            // drag starts); that re-enters through the bounds notice.
            listbox.setFrameSize(size)
        }
        let whole = NSSize(width: width, height: size.height + topPadding)
        if document.frame.size != whole { document.setFrameSize(whole) }

        let animate = animated && window != nil
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        // Rows out of the window, and the dragged rows for the length of
        // the drag, leave the listbox first, so the rows this pass mounts
        // reuse them: a jump down the list swaps the whole window, and
        // would otherwise build a second set of row views. They are
        // re-mounted fresh, in place, when they are next wanted.
        let seen = Set(state.items.map(\.key))
        // They stay in the listbox, hidden: taking a row out and
        // putting it back rebuilds its layers, most of a mount's cost.
        for (key, row) in mounted where !seen.contains(key) {
            row.isHidden = true
            row.reset()
            pool.append(row)
            mounted[key] = nil
        }
        // A fast scroll: the rows not yet on screen are left for `fill`.
        var deferred: Set<String> = []
        if skipMounts {
            deferred = Set(state.items.lazy.filter { self.mounted[$0.key] == nil }.map(\.key))
        }
        backlog = !deferred.isEmpty
        var rowMoved = false
        // A selected row's menu acts on the whole selection, so the
        // selection stays live while it is up, whoever has the keys.
        let live = emphasized
            || (menuActsOnSelection && menuTargetKey.map { model.selection.isSelected($0) } == true)
        for item in state.items where !deferred.contains(item.key) {
            let frame = NSRect(x: 0, y: item.top, width: width, height: item.height)
            let rowState = DndRowState(
                selected: item.selected, selFirst: item.selFirst, selLast: item.selLast,
                emphasized: live, depth: item.depth,
                dropGroup: item.dropGroup, dropGroupHead: item.dropGroupHead
            )
            let row: DndRowView
            if let existing = mounted[item.key] {
                row = existing
                if row.frame.minY != frame.minY || row.frame.height != frame.height { rowMoved = true }
                row.move(to: frame, animated: animate)
            } else {
                row = dequeueRow()
                row.key = item.key
                row.frame = frame
                if row.superview == nil { listbox.addSubview(row) }
                row.isHidden = false
                mounted[item.key] = row
                timedMounts += 1
            }
            row.selectionRadius = selectionRadius
            row.selectionInset = selectionInset
            row.selectionGap = model.config.placeholderGap
            row.selectionColor = selectionColor
            row.dormantSelectionColor = dormantSelectionColor
            row.selectionBorderColor = selectionBorderColor
            row.dormantSelectionBorderColor = dormantSelectionBorderColor
            row.lightSelectionAppearance = lightSelectionAppearance
            row.darkSelectionAppearance = darkSelectionAppearance
            row.menuOutlineColor = menuOutlineColor
            row.menuWashColor = menuWashColor
            row.menuWashAlpha = menuWashAlpha
            row.outlinesSelectedMenuTarget = !menuActsOnSelection
            row.outlinesDropGroupHead = outlinesDropGroupHead
            row.menuTarget = item.key == menuTargetKey
            if row.apply(rowState) {
                let start = timing == nil ? 0 : CACurrentMediaTime()
                dataSource?.dndList(self, configure: row.content, key: item.key, state: rowState)
                if timing != nil { timedConfigure += CACurrentMediaTime() - start }
            }
        }
        if let slot = trailerSlot, let top = state.trailerTop {
            // The web's rule: the trailer slides only when a row that
            // was already on screen moved (one added or removed above
            // it, a drag's slot opening). When none did (first paint, a
            // row appended or removed at the very end) the rows pop,
            // and so does the trailer.
            let frame = NSRect(x: 0, y: top, width: width, height: model.config.trailerHeight)
            slot.dndMove(to: frame, animated: animate && rowMoved && slot.placed)
            slot.placed = true
        }
        renderPlaceholder(state.placeholderSlot, depth: state.placeholderDepth)
        // On rails the stack slides to the drop's depth.
        if let drag = model.drag, let rail = rail(depth: drag.depth, startDepth: drag.startDepth) {
            overlay?.setRailLeft(rail.left)
        }
    }

    /// The drag stack's rails at `depth` (`DndDragOverlay.Rail`), on
    /// screen: the rows' left edge indented by the depth, their right
    /// edge, and the grabbed row's own indent to take out of the
    /// snapshots. Nil with no depth policy.
    private func rail(depth: Int, startDepth: Int) -> DndDragOverlay.Rail? {
        guard let policy = depthPolicy else { return nil }
        let rows = listbox.convert(listbox.bounds.insetBy(dx: selectionInset, dy: 0), to: nil)
        let screen = window?.convertToScreen(rows) ?? rows
        return DndDragOverlay.Rail(
            left: screen.minX + CGFloat(depth) * policy.indent,
            right: screen.maxX,
            shift: CGFloat(startDepth) * policy.indent)
    }

    private func dequeueRow() -> DndRowView {
        if let row = pool.popLast() { return row }
        return DndRowView(content: dataSource?.dndListMakeRowContent(self) ?? NSView())
    }

    /// The placeholder is a sibling of the scroll view, in viewport
    /// coordinates, so it does not ride the scrolled content. When the
    /// slot changes, the shade at the old slot fades out in place while
    /// one at the new slot fades in, so two (or, on a fast sweep, a few)
    /// show at once; every shade is re-placed on each pass so those still
    /// fading track their slots through autoscroll. Moving back onto a
    /// slot still fading out turns that shade round.
    private func renderPlaceholder(_ slot: Int?, depth: Int) {
        if liveShade?.slot != slot {
            if let live = liveShade { fade(live, to: 0) }
            liveShade = nil
            if let slot {
                let next = shades.first { $0.slot == slot && $0.target == 0 }
                    ?? shades.first { $0.isIdle }
                    ?? makeShade()
                next.slot = slot
                liveShade = next
                fade(next, to: 1)
            }
        }
        // The live shade is at the drop's depth (a change of depth in
        // one slot moves it, no crossfade); fading ones keep theirs.
        liveShade?.depth = depth
        let h = model.config.itemHeight
        let width = scrollView.contentView.bounds.width - selectionInset * 2
        var color = placeholderColor.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            color = placeholderColor.cgColor
        }
        let indent = depthPolicy?.indent ?? 0
        for shade in shades {
            shade.layer?.backgroundColor = color
            shade.layer?.cornerRadius = selectionRadius
            guard let s = shade.slot else { continue }
            // Indented by its depth: left edge in, width less.
            let inset = CGFloat(shade.depth) * indent
            shade.frame = NSRect(
                x: selectionInset + inset, y: model.slotTop(s) - scrollTop,
                width: max(0, width - inset), height: h - model.config.placeholderGap
            )
        }
    }

    private func makeShade() -> DndPlaceholderShade {
        let shade = DndPlaceholderShade()
        addSubview(shade, positioned: .below, relativeTo: scrollView)
        shades.append(shade)
        return shade
    }

    /// Fade from wherever the shade is now (mid-fade included), taking
    /// the share of the fade time the remaining distance needs.
    private func fade(_ shade: DndPlaceholderShade, to alpha: CGFloat) {
        shade.target = alpha
        let animate = window != nil && drivesFrames
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard animate else {
            shade.alphaValue = alpha
            return
        }
        let from = CGFloat(shade.layer?.presentation()?.opacity ?? Float(shade.alphaValue))
        shade.alphaValue = from
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.placeholderFadeDuration * abs(alpha - from)
            shade.animator().alphaValue = alpha
        }
    }

    // MARK: Focus

    public override func becomeFirstResponder() -> Bool {
        defer { focusChanged() }
        return true
    }

    public override func resignFirstResponder() -> Bool {
        defer { DispatchQueue.main.async { [weak self] in self?.focusChanged() } }
        return true
    }

    /// Selection is live while the list has the keyboard, dormant
    /// otherwise (Finder's model; the web's `:focus-within`).
    @objc private func focusChanged() {
        let next = window?.firstResponder === self && window?.isKeyWindow == true
        guard next != emphasized else { return }
        emphasized = next
        onFocusChange?(next)
        render(animated: false)
    }

    // MARK: Pointer

    private func viewportPoint(_ event: NSEvent) -> CGPoint {
        convert(event.locationInWindow, from: nil)
    }

    private func modifiers(_ event: NSEvent) -> DndModifiers { event.dndModifiers }

    /// The row under a viewport point, by the rows as laid out.
    public func key(at point: CGPoint) -> String? {
        guard scrollView.frame.contains(point) else { return nil }
        let p = listbox.convert(point, from: self)
        return mounted.first { $0.value.frame.contains(p) }?.key
    }

    public override func mouseDown(with event: NSEvent) {
        if takesFocus { window?.makeFirstResponder(self) }
        pointerDown(at: viewportPoint(event), modifiers: modifiers(event))
    }

    public override func mouseDragged(with event: NSEvent) {
        pointerDragged(to: viewportPoint(event))
    }

    public override func mouseUp(with event: NSEvent) {
        let wasDragging = model.isDragging
        let key = key(at: viewportPoint(event))
        pointerUp(modifiers: modifiers(event))
        if !wasDragging, event.clickCount == 2, let key {
            delegate?.dndList(self, didDoubleClick: key)
        }
    }

    func contextMenu(for event: NSEvent) -> NSMenu? {
        let point = viewportPoint(event)
        guard let key = key(at: point) else { return nil }
        // A right-click leaves the selection alone: on a selected row
        // the menu is the selection's, on any other that row's alone.
        // While the menu is up the row is outlined if it is outside the
        // selection, and the selection stays live if it is not.
        let keys = model.selection.isSelected(key) ? model.selection.selectedKeys : [key]
        guard let menu = delegate?.dndList(self, menuFor: keys) else { return nil }
        setMenuTarget(key)
        if let menuCloseObserver { NotificationCenter.default.removeObserver(menuCloseObserver) }
        menuCloseObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didEndTrackingNotification, object: menu, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.endMenu() }
        }
        return menu
    }

    private func endMenu() {
        if let menuCloseObserver { NotificationCenter.default.removeObserver(menuCloseObserver) }
        menuCloseObserver = nil
        setMenuTarget(nil)
    }

    private func setMenuTarget(_ key: String?) {
        guard key != menuTargetKey else { return }
        menuTargetKey = key
        render(animated: false)
    }

    // The pointer entry points take viewport coordinates (this view's
    // own, y down). The mouse overrides above call them; so does a
    // script.

    public func pointerDown(at point: CGPoint, modifiers: DndModifiers = []) {
        syncViewport()
        scrollTarget = nil
        model.pointerDown(key: key(at: point), at: point, modifiers: modifiers)
        render()
    }

    public func pointerDragged(to point: CGPoint) {
        syncViewport()
        guard let phase = model.pointerDragged(to: point), let drag = model.drag else { return }
        let windowPoint = convert(point, to: nil)
        let screenPoint = window?.convertPoint(toScreen: windowPoint) ?? windowPoint
        if phase == .began {
            // Before the render below takes the dragged rows out.
            beginDrag(drag, cursor: screenPoint)
        }
        overlay?.update(cursor: screenPoint)
        autoscroll.buffer = model.config.autoscrollBuffer
        autoscroll.confine = model.config.confineAutoscroll
        autoscroll.update(pointer: point, viewport: model.viewport)
        render()
        delegate?.dndList(self, dragDidMoveTo: windowPoint, keys: drag.keys)
        updateTicker()
    }

    public func pointerUp(modifiers: DndModifiers = []) {
        guard let drag = model.drag else {
            model.click(modifiers: modifiers)
            render()
            return
        }
        let windowPoint = convert(drag.pointer, to: nil)
        let consumed = delegate?.dndList(self, dragWillEndAt: windowPoint, keys: drag.keys) ?? false
        let move = model.endDrag(consumed: consumed)
        finishDrag()
        render()
        if let move {
            delegate?.dndList(self, didMove: move)
        }
    }

    // MARK: Another list's drag

    /// Another list's drag is at `windowPoint` (a board's lanes; the
    /// host hit-tests and tells the list under the pointer): the rows
    /// from the slot down step aside, the placeholder shows there, and
    /// the list scrolls near its edges. `probeDy` is the dragging
    /// list's (`model.drag?.probeDy`). Returns the slot, nil off the
    /// list.
    @discardableResult
    public func setForeignHover(windowPoint: NSPoint, probeDy: CGFloat = 0) -> Int? {
        syncViewport()
        let point = convert(windowPoint, from: nil)
        let slot = model.setForeignHover(pointer: point, probeDy: probeDy)
        if slot != nil {
            autoscroll.buffer = model.config.autoscrollBuffer
            autoscroll.confine = model.config.confineAutoscroll
            autoscroll.update(pointer: point, viewport: model.viewport)
        } else {
            autoscroll.stop()
        }
        render()
        updateTicker()
        return slot
    }

    /// The slot another list's drag would land in, as last shown.
    public var foreignHoverIndex: Int? { model.foreignHover?.index }

    public func clearForeignHover() {
        guard model.foreignHover != nil else { return }
        model.clearForeignHover()
        autoscroll.stop()
        render()
        updateTicker()
    }

    /// The drag stack at half size (eased), for as long as the host
    /// has it over a drop point outside the list: the delegate sets it
    /// from `dragDidMoveTo`. Each drag starts full size.
    public var dragStackShrunk: Bool {
        get { overlay?.shrunk ?? false }
        set { overlay?.shrunk = newValue }
    }

    /// Escape: the drag ends with nothing moved.
    public func cancelDrag() {
        guard model.cancelDrag() else { return }
        finishDrag()
        render()
    }

    private func abortDrag() {
        model.cancelDrag()
        if overlay != nil { finishDrag() }
    }

    private func beginDrag(_ drag: DndListModel.Drag, cursor: CGPoint) {
        let stack = drag.keys.compactMap { mounted[$0] }.prefix(model.config.dragStackCount)
        let grabRow = mounted[drag.grabKey] ?? stack.first
        // The stack is as wide as the selection, not the row: the
        // margins of an inset list stay behind.
        let grabInWindow = grabRow.map {
            $0.convert($0.bounds.insetBy(dx: selectionInset, dy: 0), to: nil)
        } ?? .zero
        let grabRect = window?.convertToScreen(grabInWindow) ?? grabInWindow
        let itemSize = CGSize(
            width: listbox.frame.width - selectionInset * 2,
            height: model.config.itemHeight - model.config.placeholderGap
        )
        var background = NSColor.windowBackgroundColor.cgColor
        var accent = badgeColor.cgColor
        var badgeInk = badgeTextColor.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            background = dragBackgroundColor.cgColor
            accent = badgeColor.cgColor
            badgeInk = badgeTextColor.cgColor
        }
        overlay = DndDragOverlay(
            parent: window,
            snapshots: stack.compactMap { $0.snapshot() },
            itemSize: itemSize,
            totalCount: drag.keys.count,
            cursor: cursor,
            grabRect: grabRect,
            radius: selectionRadius,
            background: background,
            badgeColor: accent,
            badgeTextColor: badgeInk,
            shadow: dragShadow,
            badgeText: drag.keys.count > 1 ? badgeText(drag.keys.count) : nil,
            rail: rail(depth: drag.startDepth, startDepth: drag.startDepth)
        )
        // Wherever the keyboard is, Escape cancels while a drag is up.
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53, let self, self.model.isDragging else { return event }
            self.cancelDrag()
            return nil
        }
        delegate?.dndList(self, dragDidBegin: drag.keys)
    }

    private func finishDrag() {
        overlay?.stop()
        overlay = nil
        autoscroll.stop()
        if let escapeMonitor {
            NSEvent.removeMonitor(escapeMonitor)
            self.escapeMonitor = nil
        }
        updateTicker()
        delegate?.dndListDragDidEnd(self)
    }

    // MARK: Frames

    /// One display link drives the three things that move by themselves:
    /// autoscroll, the smooth scroll to a row, and the drag stack. It
    /// runs only while one of them is live.
    private func updateTicker() {
        let wanted = drivesFrames && window != nil
            && (overlay != nil || autoscroll.direction != nil || scrollTarget != nil || backlog)
        if wanted, link == nil {
            lastTick = 0
            let link = displayLink(target: self, selector: #selector(tick(_:)))
            link.add(to: .main, forMode: .common)
            self.link = link
        } else if !wanted, let link {
            link.invalidate()
            self.link = nil
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        let dt = lastTick == 0 ? 1.0 / 60 : link.timestamp - lastTick
        lastTick = link.timestamp
        step(dt: min(max(dt, 0), 0.05))
    }

    /// Advance everything time-driven by `dt` seconds.
    public func step(dt: TimeInterval) {
        let delta = autoscroll.step(dt: dt)
        if delta != 0 { setScrollTop(scrollTop + delta) }

        if let target = scrollTarget {
            // Close 35% of the distance per 60 Hz frame: tight enough to
            // keep up with a held arrow key.
            let goal = min(target, model.maxScrollTop)
            let diff = goal - scrollTop
            if abs(diff) < 1 {
                setScrollTop(goal)
                scrollTarget = nil
            } else {
                setScrollTop(scrollTop + diff * dndLerpFactor(perFrame: 0.35, dt: dt))
            }
        }

        overlay?.step(dt: dt)
        fill()
        updateTicker()
    }

    // MARK: Keyboard

    public override func keyDown(with event: NSEvent) {
        guard let action = event.dndKeyAction, perform(action) else {
            if unhandledKey?(event) == true { return }
            super.keyDown(with: event)
            return
        }
    }

    /// ⌘A arrives here when the app has an Edit > Select All item.
    public override func selectAll(_ sender: Any?) {
        perform(.selectAll)
    }

    /// Run a key action. False when the list does not answer it.
    @discardableResult
    public func perform(_ action: DndKeyAction) -> Bool {
        if model.isDragging {
            if action == .clear { cancelDrag() }
            return true
        }
        syncViewport()
        if action == .navigate(.down), model.config.arrowNavigate, model.navigateDownIsPastEnd,
           delegate?.dndListNavigatePastEnd(self) == true {
            return true
        }
        guard let result = model.handleKey(action) else { return false }
        render()
        if let move = result.move {
            delegate?.dndList(self, didMove: move)
        }
        if let key = result.scrollTo { scrollToKey(key) }
        return true
    }

    // MARK: Harness

    /// What is on screen, in viewport coordinates: for the harness.
    public struct DebugFrame {
        public var scrollTop: CGFloat
        public var listHeight: CGFloat
        public var rows: [(key: String, frame: CGRect, selected: Bool)]
        /// Under a depth policy: the row a nesting drop goes under.
        public var dropGroupHead: String?
        public var placeholder: CGRect?
        public var trailer: CGRect?
        /// The drag stack, lead first, in this view's coordinates.
        public var stack: [CGRect]
        public var stackImages: [CGImage]
        /// On rails, how far each snapshot is drawn left of its item,
        /// at its full `stackImageWidth`, clipped by the item.
        public var stackShift: CGFloat
        public var stackImageWidth: CGFloat
        public var mountedCount: Int
    }

    public var debugFrame: DebugFrame {
        let rows = mounted.values
            .sorted { $0.frame.minY < $1.frame.minY }
            .map { (key: $0.key, frame: convert($0.frame, from: listbox), selected: $0.state?.selected ?? false) }
        let stack = (overlay?.itemFrames ?? []).map { rect -> CGRect in
            let inWindow = window?.convertFromScreen(rect) ?? rect
            return convert(inWindow, from: nil)
        }
        return DebugFrame(
            scrollTop: scrollTop,
            listHeight: listbox.frame.height,
            rows: rows,
            dropGroupHead: mounted.values.first { $0.state?.dropGroupHead == true }?.key,
            placeholder: liveShade?.frame,
            trailer: trailerSlot.map { convert($0.frame, from: listbox) },
            stack: stack,
            stackImages: overlay?.images ?? [],
            stackShift: overlay?.rail?.shift ?? 0,
            stackImageWidth: listbox.frame.width - selectionInset * 2,
            mountedCount: mounted.count
        )
    }
}

/// Public for a view that is not a `DndListView` and answers the same
/// keys (the Mac Calendar's table, `AgendaTable.swift`).
extension NSEvent {
    public var dndModifiers: DndModifiers {
        var mods: DndModifiers = []
        if modifierFlags.contains(.shift) { mods.insert(.shift) }
        if modifierFlags.contains(.command) { mods.insert(.command) }
        if modifierFlags.contains(.option) { mods.insert(.option) }
        return mods
    }

    /// What a key press asks of a list; nil for a key it does not
    /// answer.
    public var dndKeyAction: DndKeyAction? {
        let key: DndKey
        switch specialKey {
        case .upArrow: key = .up
        case .downArrow: key = .down
        default:
            if keyCode == 53 {
                key = .escape
            } else if charactersIgnoringModifiers?.lowercased() == "a" {
                key = .a
            } else {
                return nil
            }
        }
        return MonoplanDndCore.dndKeyAction(key, dndModifiers)
    }
}

/// The scroll view's document: the listbox, under the list's top
/// padding. A press on the padding is the listbox's, as one on the
/// blank space under the rows is.
final class DndDocument: NSView {
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point).map { $0 === self ? subviews.first ?? self : $0 }
    }
}

/// The list's scroll view. With `scrolls` off the wheel is not its to
/// take, and climbs the responder chain to the scrolling view around the
/// list.
final class DndScrollView: NSScrollView {
    var scrolls = true

    override func scrollWheel(with event: NSEvent) {
        // A sideways scroll is not this list's either: it goes to the
        // view around it (a board's strip of lanes).
        let sideways = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
        if scrolls, !sideways {
            super.scrollWheel(with: event)
        } else {
            nextResponder?.scrollWheel(with: event)
        }
    }
}

/// One placeholder shade. `target` is the alpha it is heading to: 1 for
/// the live shade, 0 for the rest.
final class DndPlaceholderShade: NSView {
    var slot: Int?
    /// The drop depth it marks, under a depth policy.
    var depth = 0
    var target: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        alphaValue = 0
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Faded out and done: free for another slot.
    var isIdle: Bool {
        target == 0 && (layer?.animationKeys()?.isEmpty ?? true)
    }
}
#endif
