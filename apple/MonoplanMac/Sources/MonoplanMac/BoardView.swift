// A list as a board (`spec/board.md`): the web's `Board.tsx`. Five
// fixed lanes, Backlog | To do | In progress | Review | Done, each a
// `DndListView` of cards. The four open lanes are the list's one Open
// order split by state; Done is the list's closed items, newest first.
//
// A card dragged within its lane is a reorder; dragged onto another
// lane it takes that lane's state, and in an open lane the slot the
// placeholder showed (`DndListView.setForeignHover`). Either is one
// `Engine.moveToLane` call, so one undo step. Onto the sidebar it goes
// as a list's rows do (`ItemListDrop`).
//
// A lane's name opens a menu whose one action hides it; the toolbar's
// struck eye brings hidden lanes back (`MainSplit.swift`). Which are
// hidden is this Mac's alone (`ListViewStore`).
//
// Not here yet, both in the web's: the saved default view, and the item
// panel as a lane's capture page (a lane's new-card row adds on Return
// alone).

import AppKit
import MonoplanCore
import MonoplanDnd
import MonoplanDndCore
import MonoplanMacKit
import SwiftUI

/// One lane: its state and its cards, in the order shown.
struct BoardLane: Equatable {
    let state: ItemState
    var rows: [ItemListRow]
}

struct BoardView: NSViewRepresentable {
    /// The lanes, left to right. Done is the last, and is not a state
    /// a card is cancelled into: a cancelled card sits there too.
    static let states: [ItemState] = [.backlog, .todo, .inProgress, .review, .done]

    /// Three lines of the card's title, its padding above and below,
    /// and `cardGap`. The web's `CARD_GAP`.
    static let cardHeight: CGFloat = 68
    static let cardGap: CGFloat = 6
    /// Empty space under a lane's last row, and its new-item row's height.
    static let listFoot: CGFloat = 8
    static let addRowHeight: CGFloat = 32
    static let laneWidth: CGFloat = 240
    static let laneGap: CGFloat = 10
    static let margin: CGFloat = 12

    /// What is shown: a change of it is another list's board.
    let surface: Surface
    let lanes: [BoardLane]
    /// The lanes not shown (`spec/board.md` "Lane visibility").
    let hidden: [ItemState]
    /// The item whose panel is open, if one is.
    let selected: String?
    /// The lanes as the model has them now: read straight after a
    /// drop, so the cards are where they landed before the next view
    /// update.
    let current: () -> [BoardLane]
    let select: (ItemListRow?) -> Void
    let selectedCount: (Int) -> Void
    let toggle: (ItemListRow, Bool) -> Void
    /// Cards of one lane were dropped into the lane `state`, above its
    /// card `before` (nil: at its end).
    let move: ([String], ItemState, String?) -> Void
    /// A lane's new-card row sent this text.
    let add: (String, ItemState) -> Void
    /// "Hide" was picked from a lane's menu.
    let hide: (ItemState) -> Void
    let menu: ([ItemListRow]) -> [AgendaTable.RowAction?]
    var drop: ItemListDrop?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> BoardStrip {
        let strip = BoardStrip()
        context.coordinator.build(strip)
        return strip
    }

    func updateNSView(_ strip: BoardStrip, context: Context) {
        context.coordinator.apply(self)
    }

    final class Coordinator: NSObject, DndListDataSource, DndListDelegate {
        private struct Lane {
            let state: ItemState
            let view: BoardLaneView
            let list: DndListView
            /// Nil on Done: a card is not made done.
            let addRow: ItemAddRow?
            var rows: [ItemListRow] = []
        }

        var parent: BoardView
        /// All five, whichever are shown.
        private var lanes: [Lane] = []
        /// The lanes not on the strip, as last applied.
        private var hidden: [ItemState] = []
        /// The lanes on the strip, left to right.
        private var showing: [Lane] { lanes.filter { !hidden.contains($0.state) } }
        private var rows: [String: ItemListRow] = [:]
        private weak var strip: BoardStrip?
        private var surface: Surface?
        /// The model's selection as last carried into the lanes.
        private var synced: String?
        /// Inside `apply`, or clearing the other lanes: the lists' own
        /// notices are not the user's.
        private var quiet = false
        private var counted = 0
        /// Cards a drop moved: selected in their lane once they are
        /// there.
        private var landing: (state: ItemState, ids: [String])?
        /// Waiting for the button to come up before bringing the
        /// pressed card's lane into view (`revealAfterPress`).
        private var upMonitor: Any?
        /// The press became a drag: nothing to bring into view.
        private var dragged = false

        init(_ parent: BoardView) {
            self.parent = parent
        }

        func build(_ strip: BoardStrip) {
            self.strip = strip
            strip.arrow = { [weak self] by in self?.step(by) ?? false }
            lanes = BoardView.states.map { state in
                var config = DndConfig()
                config.itemHeight = BoardView.cardHeight
                config.placeholderGap = BoardView.cardGap
                config.bottomPadding = BoardView.listFoot
                config.clearOnBlankClick = true
                // Done is by time: its cards drag out, never about.
                config.reorder = state != .done
                let list = DndListView(config: config)
                list.dataSource = self
                list.delegate = self
                list.selectionInset = BoardCard.inset
                list.selectionRadius = BoardCard.radius
                list.applyTokens(ground: .surfaceCard)
                // A selected card is one solid surface, no outline (the
                // web's `[aria-selected] .row.row-card`).
                var addRow: ItemAddRow?
                if state != .done {
                    let row = ItemAddRow(edge: BoardCard.inset + 10)
                    row.commit = { [weak self] text, _, _ in self?.parent.add(text, state) }
                    // The keyboard is in the lane's field: the lane
                    // comes wholly into view.
                    row.began = { [weak self, weak list] in
                        guard let self, let list, let lane = self.lane(of: list) else { return }
                        self.strip?.reveal(lane.view, animated: true)
                    }
                    row.leave = { [weak list] toLastRow in
                        guard let list else { return }
                        list.window?.makeFirstResponder(list)
                        if toLastRow { list.perform(.selectOnlyLast) }
                    }
                    list.setTrailer(row, height: BoardView.addRowHeight)
                    addRow = row
                }
                let view = BoardLaneView(title: ItemPanel.statusLabel(state), list: list)
                if let addRow {
                    view.trailerHeight = BoardView.addRowHeight
                    // The header's "+": the keyboard into the lane's
                    // new-item row, brought into view.
                    view.add = { [weak list, weak addRow] in
                        addRow?.focus()
                        list?.scrollToTrailer()
                    }
                }
                view.hide = { [weak self] in self?.parent.hide(state) }
                // The last lane showing stays.
                view.canHide = { [weak self] in (self?.showing.count ?? 0) > 1 }
                return Lane(state: state, view: view, list: list, addRow: addRow)
            }
            hidden = parent.hidden
            strip.lanes = showing.map(\.view)
        }

        // MARK: The model's state, shown

        func apply(_ next: BoardView) {
            quiet = true
            defer {
                quiet = false
                let count = lanes.reduce(0) { $0 + $1.list.selectedKeys.count }
                if count != counted {
                    DispatchQueue.main.async { [weak self] in self?.count() }
                }
            }
            let moved = surface != next.surface
            // Text typed under the last list is that list's card.
            if moved { for lane in lanes { lane.addRow?.flush() } }
            parent = next
            surface = next.surface
            if next.hidden != hidden { hide(next.hidden, telling: !moved) }
            take(next.lanes, animated: !moved)
            if moved {
                for lane in lanes { lane.list.scrollToTop() }
                strip?.scrollToStart()
            }

            guard next.selected != synced || moved else { return }
            synced = next.selected
            if let id = next.selected,
               let at = lanes.firstIndex(where: { lane in
                   !hidden.contains(lane.state) && lane.rows.contains { $0.id == id }
               }) {
                for (i, lane) in lanes.enumerated() where i != at { clear(lane.list) }
                let list = lanes[at].list
                if list.selectedKeys != [id] {
                    list.model.selection.setSelectedKeys([id])
                    list.render()
                    list.scrollToKey(id)
                    strip?.reveal(lanes[at].view, animated: false)
                }
            } else if lanes.reduce(0, { $0 + $1.list.selectedKeys.count }) == 1 || moved {
                for lane in lanes { clear(lane.list) }
            }
        }

        /// The lanes on the strip are all but these. A lane going off it
        /// gives up its selection and the text in its new-card row,
        /// which is added first. `telling`: the model hears of a
        /// selection lost (not when the board is another list's now).
        private func hide(_ next: [ItemState], telling: Bool) {
            var deselected = false
            for lane in lanes where next.contains(lane.state) && !hidden.contains(lane.state) {
                lane.addRow?.flush()
                if let window = lane.view.window, let responder = window.firstResponder as? NSView,
                   responder.isDescendant(of: lane.view) {
                    window.makeFirstResponder(nil)
                }
                if !lane.list.selectedKeys.isEmpty {
                    clear(lane.list)
                    deselected = true
                }
            }
            hidden = next
            strip?.lanes = showing.map(\.view)
            // Inside a view update the model is told after it.
            if deselected, telling {
                DispatchQueue.main.async { [weak self] in self?.told() }
            }
        }

        /// The lanes' cards. A lane whose cards are as they were is
        /// left alone.
        private func take(_ next: [BoardLane], animated: Bool) {
            var changed = false
            for i in lanes.indices {
                let rows = next.first { $0.state == lanes[i].state }?.rows ?? []
                guard rows != lanes[i].rows else { continue }
                changed = true
                let grew = rows.count > lanes[i].rows.count
                lanes[i].rows = rows
                lanes[i].view.count = rows.count
                if grew { lanes[i].addRow?.settle() }
            }
            guard changed else { return }
            // The lookup first: a card a lane gains is configured as
            // its list takes the order.
            rows = [:]
            for lane in lanes {
                for row in lane.rows { rows[row.id] = row }
            }
            for lane in lanes {
                lane.list.setOrder(lane.rows.map(\.id), animated: animated)
                lane.list.reloadRows()
                if lane.addRow?.isEditing == true { lane.list.scrollToTrailer() }
            }
            if let landing, let lane = lanes.first(where: { $0.state == landing.state }) {
                let there = landing.ids.filter { id in lane.rows.contains { $0.id == id } }
                if !there.isEmpty {
                    self.landing = nil
                    for other in lanes where other.list !== lane.list { clear(other.list) }
                    lane.list.model.selection.setSelectedKeys(there)
                    lane.list.render()
                    // Inside a view update the model is told after it.
                    if quiet {
                        DispatchQueue.main.async { [weak self] in self?.told() }
                    } else {
                        told()
                    }
                }
            }
        }

        private func clear(_ list: DndListView) {
            guard !list.selectedKeys.isEmpty else { return }
            let was = quiet
            quiet = true
            list.model.selection.clear()
            list.render()
            quiet = was
        }

        private func lane(of list: DndListView) -> Lane? {
            lanes.first { $0.list === list }
        }

        /// The lane under a point of the window, where the strip shows it.
        private func lane(at windowPoint: NSPoint) -> Lane? {
            guard let strip, strip.convert(strip.bounds, to: nil).contains(windowPoint) else { return nil }
            return showing.first { $0.view.convert($0.view.bounds, to: nil).contains(windowPoint) }
        }

        // MARK: DndListDataSource

        func dndListMakeRowContent(_ list: DndListView) -> NSView { BoardCard() }

        func dndList(_ list: DndListView, configure content: NSView, key: String, state: DndRowState) {
            guard let content = content as? BoardCard, let row = rows[key] else { return }
            content.show(row, selected: state.selected) { [weak self] done in
                guard let self, let row = self.rows[key] else { return }
                self.parent.toggle(row, done)
            }
        }

        // MARK: DndListDelegate

        /// A reorder within a lane: the lane's state, a place in it.
        func dndList(_ list: DndListView, didMove keys: [String], before: String?) {
            guard let lane = lane(of: list) else { return }
            parent.move(keys, lane.state, before)
            take(parent.current(), animated: true)
        }

        /// One selection across the board: a lane that gains one takes
        /// it from the others.
        func dndListSelectionDidChange(_ list: DndListView) {
            guard !quiet else { return }
            if !list.selectedKeys.isEmpty {
                for lane in lanes where lane.list !== list { clear(lane.list) }
            }
            told()
            if !list.selectedKeys.isEmpty, let lane = lane(of: list) { revealAfterPress(lane.view) }
        }

        /// Bring the lane of a card just selected wholly into view. A
        /// press waits for the button to come up, and does nothing if
        /// it became a drag: the lane must not slide out from under
        /// the pointer as a drag begins.
        private func revealAfterPress(_ view: BoardLaneView) {
            if let upMonitor { NSEvent.removeMonitor(upMonitor) }
            upMonitor = nil
            guard NSEvent.pressedMouseButtons & 1 != 0 else {
                strip?.reveal(view, animated: true)
                return
            }
            dragged = false
            upMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self, weak view] event in
                guard let self else { return event }
                if let upMonitor = self.upMonitor { NSEvent.removeMonitor(upMonitor) }
                self.upMonitor = nil
                if !self.dragged, let view { self.strip?.reveal(view, animated: true) }
                return event
            }
        }

        func dndList(_ list: DndListView, dragDidBegin keys: [String]) {
            dragged = true
        }

        /// ← and → : the keyboard, and the selection, to the lane
        /// before or after the one that has it, onto the card as far
        /// down as the one left (the lane's last, if it has fewer; none
        /// in an empty lane), the lane brought wholly into view. False
        /// when no lane has the keyboard.
        private func step(_ by: Int) -> Bool {
            let lanes = showing
            guard let window = strip?.window, let responder = window.firstResponder as? NSView,
                  let at = lanes.firstIndex(where: { responder === $0.list || responder.isDescendant(of: $0.list) })
            else { return false }
            let to = at + by
            // The first lane's ← and the last's → : the key is still the board's.
            guard lanes.indices.contains(to) else { return true }
            let from = lanes[at]
            let target = lanes[to]
            let index = from.rows.firstIndex { from.list.selectedKeys.contains($0.id) } ?? 0
            let was = quiet
            quiet = true
            for lane in self.lanes where lane.list !== target.list { clear(lane.list) }
            if !target.rows.isEmpty {
                let id = target.rows[min(index, target.rows.count - 1)].id
                target.list.model.selection.setSelectedKeys([id])
                target.list.render()
                target.list.scrollToKey(id)
            }
            quiet = was
            window.makeFirstResponder(target.list)
            told()
            strip?.reveal(target.view, animated: true)
            return true
        }

        /// Tell the model what is selected now.
        private func told() {
            let keys = lanes.flatMap(\.list.selectedKeys)
            let one = keys.count == 1 ? rows[keys[0]] : nil
            synced = one?.id
            parent.select(one)
            count()
        }

        private func count() {
            let count = lanes.reduce(0) { $0 + $1.list.selectedKeys.count }
            guard count != counted else { return }
            counted = count
            parent.selectedCount(count)
        }

        func dndList(_ list: DndListView, dragDidMoveTo windowPoint: NSPoint, keys: [String]) {
            strip?.autoscroll(toward: windowPoint)
            let target = lane(at: windowPoint)
            let foreign = target.flatMap { $0.list === list ? nil : $0 }
            for lane in lanes {
                let over = lane.list === foreign?.list
                lane.view.dropActive = over
                // Done has no slot to show: the lane lights and no more.
                if over, lane.state != .done {
                    lane.list.setForeignHover(windowPoint: windowPoint, probeDy: list.model.drag?.probeDy ?? 0)
                } else {
                    lane.list.clearForeignHover()
                }
            }
            list.dragStackShrunk = parent.drop?.moved(windowPoint, list.window) ?? false
        }

        func dndList(_ list: DndListView, dragWillEndAt windowPoint: NSPoint, keys: [String]) -> Bool {
            guard let source = lane(of: list) else { return false }
            // In the order shown, whatever order they were picked in.
            let dragged = Set(keys)
            let cards = source.rows.filter { dragged.contains($0.id) }
            guard let target = lane(at: windowPoint) else {
                clearHover()
                guard let drop = parent.drop else { return false }
                switch drop.dropped(cards, windowPoint, list.window) {
                case .ignored:
                    return false
                case .taken(let keepsSelection):
                    if !keepsSelection { clear(list); told() }
                    return true
                }
            }
            // Its own lane: the list's reorder (`didMove`).
            guard target.list !== list else {
                clearHover()
                return false
            }
            // Where the placeholder was, read before it is taken down.
            var before: String?
            if target.state != .done, let slot = target.list.foreignHoverIndex, slot < target.rows.count {
                before = target.rows[slot].id
            }
            clearHover()
            let ids = cards.map(\.id)
            clear(list)
            landing = (target.state, ids)
            parent.move(ids, target.state, before)
            take(parent.current(), animated: true)
            return true
        }

        func dndListDragDidEnd(_ list: DndListView) {
            clearHover()
            parent.drop?.ended()
        }

        private func clearHover() {
            for lane in lanes {
                lane.view.dropActive = false
                lane.list.clearForeignHover()
            }
        }

        /// ↓ on a lane's last card goes on to its new-card row.
        func dndListNavigatePastEnd(_ list: DndListView) -> Bool {
            guard let lane = lane(of: list), let addRow = lane.addRow else { return false }
            addRow.focus()
            list.scrollToTrailer()
            return true
        }

        func dndList(_ list: DndListView, menuFor keys: [String]) -> NSMenu? {
            let actions = parent.menu(keys.compactMap { rows[$0] })
            guard !actions.isEmpty else { return nil }
            let menu = NSMenu()
            for action in actions {
                menu.addItem(action.map { ClosureMenuItem($0) } ?? .separator())
            }
            return menu
        }
    }
}

/// The board: its lanes side by side, each as tall as the pane, in a
/// view that scrolls sideways when they do not all fit.
final class BoardStrip: NSView {
    private let scroll = NSScrollView()
    private let content = FlippedView()

    var lanes: [BoardLaneView] = [] {
        didSet {
            oldValue.forEach { $0.removeFromSuperview() }
            lanes.forEach { content.addSubview($0) }
            needsLayout = true
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = content
        scroll.frame = bounds
        scroll.autoresizingMask = [.width, .height]
        addSubview(scroll)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not built from a nib") }

    override var isFlipped: Bool { true }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let margin = BoardView.margin
        let height = max(0, scroll.contentView.bounds.height - margin * 2)
        var x = margin
        for lane in lanes {
            lane.frame = NSRect(x: x, y: margin, width: BoardView.laneWidth, height: height)
            x += BoardView.laneWidth + BoardView.laneGap
        }
        let width = max(x - BoardView.laneGap + margin, scroll.contentView.bounds.width)
        content.frame = NSRect(x: 0, y: 0, width: width, height: scroll.contentView.bounds.height)
    }

    func scrollToStart() {
        stopSlide()
        place(0)
    }

    /// ← (-1) or → (1), plain, come up from a lane's list. True: taken.
    var arrow: (Int) -> Bool = { _ in false }

    override func keyDown(with event: NSEvent) {
        let plain = event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        if plain, let key = event.specialKey, key == .leftArrow || key == .rightArrow,
           arrow(key == .leftArrow ? -1 : 1) {
            return
        }
        super.keyDown(with: event)
    }

    /// Where a slide under way is headed: the next one starts from there.
    private var aim: CGFloat?
    /// Drives the slide, a frame at a time.
    private var link: CADisplayLink?
    /// Each frame closes this share of what is left in `1 / rate`
    /// seconds: quick off the mark and easing in, with no fixed length,
    /// so a held ← / → moves the goal and the slide carries on to it
    /// rather than starting over at each repeat (a timed ease-in-out
    /// stuttered there).
    private static let rate: Double = 18

    /// Bring a lane wholly into view, with the board's margin beside
    /// it, by the least scrolling that does; a lane already in view
    /// moves nothing. A lane wider than the view shows its left edge.
    /// The scroller shows while it moves, as it does for the user's own
    /// scrolling.
    func reveal(_ lane: BoardLaneView, animated: Bool) {
        layoutSubtreeIfNeeded()
        let clip = scroll.contentView
        let visible = clip.bounds.width
        let furthest = max(0, content.frame.width - visible)
        let from = aim ?? clip.bounds.origin.x
        let low = lane.frame.minX - BoardView.margin
        let high = lane.frame.maxX + BoardView.margin
        var x = from
        if low < from || high - low > visible { x = low } else if high > from + visible { x = high - visible }
        x = min(max(x, 0), furthest)
        guard x != from else { return }
        scroll.flashScrollers()
        guard animated, window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            stopSlide()
            place(x)
            return
        }
        aim = x
        if link == nil {
            let link = displayLink(target: self, selector: #selector(slide(_:)))
            link.add(to: .main, forMode: .common)
            self.link = link
        }
    }

    @objc private func slide(_ link: CADisplayLink) {
        guard let aim else { return stopSlide() }
        let at = scroll.contentView.bounds.origin.x
        let dt = max(0, link.targetTimestamp - link.timestamp)
        let next = at + (aim - at) * CGFloat(1 - exp(-Self.rate * dt))
        if abs(aim - next) < 0.5 {
            stopSlide()
            place(aim)
        } else {
            place(next)
        }
    }

    private func stopSlide() {
        link?.invalidate()
        link = nil
        aim = nil
    }

    /// The strip at `x`, the scroller with it.
    private func place(_ x: CGFloat) {
        let clip = scroll.contentView
        clip.scroll(to: NSPoint(x: x, y: 0))
        scroll.reflectScrolledClipView(clip)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stopSlide() }
    }

    /// A drag near the strip's left or right edge scrolls it that way,
    /// a step for each move of the pointer (the web's `H_SCROLL_EDGE`
    /// and `H_SCROLL_STEP`).
    func autoscroll(toward windowPoint: NSPoint) {
        let point = convert(windowPoint, from: nil)
        guard bounds.contains(point) else { return }
        let edge: CGFloat = 48
        let step: CGFloat = 14
        let clip = scroll.contentView
        let furthest = max(0, content.frame.width - clip.bounds.width)
        var x = clip.bounds.origin.x
        if point.x < edge { x -= step } else if point.x > bounds.width - edge { x += step } else { return }
        x = min(max(x, 0), furthest)
        guard x != clip.bounds.origin.x else { return }
        stopSlide()
        place(x)
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// One lane: its name and how many cards it holds, over its list.
final class BoardLaneView: NSView {
    private static let header: CGFloat = 36
    private let name = NSTextField(labelWithString: "")
    private let tally = NSTextField(labelWithString: "")
    private let list: DndListView
    /// The "+" at the header's far edge, while the pointer is over the
    /// lane and the lane takes new items (`add`).
    private let plus = LaneAddButton()

    /// Begin a new item in this lane. Nil on Done, which has no "+".
    var add: (() -> Void)? {
        didSet { syncPlus() }
    }

    /// "Hide", the one action of the menu under the lane's name (the
    /// web's lane label menu), dimmed while `canHide` says no.
    var hide: () -> Void = {}
    var canHide: () -> Bool = { true }

    private func headerMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let item = ClosureMenuItem(.init(title: String(localized: "Hide"), run: { [weak self] in self?.hide() }))
        item.isEnabled = canHide()
        menu.addItem(item)
        return menu
    }

    /// A press on the name or the count: the menu, under them.
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard name.frame.union(tally.frame).insetBy(dx: -4, dy: -4).contains(point) else {
            super.mouseDown(with: event)
            return
        }
        headerMenu().popUp(positioning: nil, at: NSPoint(x: name.frame.minX, y: name.frame.maxY + 4), in: self)
    }

    /// The name and the count are drawing only: the press is the lane's.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === name || hit === tally ? self : hit
    }

    /// A right click anywhere on the header: the same menu.
    override func menu(for event: NSEvent) -> NSMenu? {
        convert(event.locationInWindow, from: nil).y < Self.header ? headerMenu() : nil
    }

    private var hovered = false {
        didSet { if hovered != oldValue { syncPlus() } }
    }

    var count = 0 {
        didSet {
            tally.stringValue = count.formatted()
            // Its width is the number's, and the ground's height the cards'.
            needsLayout = true
            needsDisplay = true
        }
    }

    /// Another lane's drag is over this one.
    var dropActive = false {
        didSet { if dropActive != oldValue { needsDisplay = true } }
    }

    /// The height of the list's new-item row, 0 with none (Done).
    var trailerHeight: CGFloat = 0 {
        didSet { if trailerHeight != oldValue { needsDisplay = true } }
    }

    /// What the ground covers: the header and the cards under it (with
    /// the new-item row and the list's foot), not the whole column, and
    /// never past it. One card more while another lane's drag shows its
    /// slot here. The view itself stays the column's height, so a drop
    /// anywhere under the cards still lands in the lane.
    private var ground: NSRect {
        let slot: CGFloat = dropActive && add != nil ? BoardView.cardHeight : 0
        let cards = CGFloat(count) * BoardView.cardHeight + slot + trailerHeight + BoardView.listFoot
        return NSRect(x: 0, y: 0, width: bounds.width, height: min(bounds.height, Self.header + cards))
    }

    init(title: String, list: DndListView) {
        self.list = list
        super.init(frame: .zero)
        name.stringValue = title
        name.font = .systemFont(ofSize: NSFont.smallSystemFontSize + 1, weight: .semibold)
        name.textColor = .textSecondary
        name.lineBreakMode = .byTruncatingTail
        // The name's size at the regular weight, in a quieter colour.
        tally.font = .systemFont(ofSize: NSFont.smallSystemFontSize + 1)
        tally.textColor = .textMuted
        tally.stringValue = "0"
        for view in [name, tally, list, plus] { addSubview(view) }
        plus.isHidden = true
        plus.onClick = { [weak self] in self?.add?() }
    }

    private func syncPlus() {
        plus.isHidden = !(hovered && add != nil)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not built from a nib") }

    override var isFlipped: Bool { true }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        // The cell's size, not the label's intrinsic one: that one
        // leaves out the cell's 2 pt each side, and a label that wide
        // truncates.
        let nameSize = Self.size(of: name)
        let tallySize = Self.size(of: tally)
        let mid = Self.header / 2 - 2
        // The "+", centred on the title's line; its room is kept
        // whether or not it shows, so the name does not move.
        let side = LaneAddButton.side
        plus.frame = NSRect(x: bounds.width - 8 - side, y: mid - side / 2, width: side, height: side)
        let room = max(0, plus.frame.minX - 6 - 12 - 6 - tallySize.width)
        let width = min(ceil(nameSize.width), room)
        name.frame = NSRect(x: 12, y: mid - nameSize.height / 2, width: width, height: nameSize.height)
        tally.frame = NSRect(
            x: name.frame.maxX + 6, y: mid - tallySize.height / 2, width: ceil(tallySize.width),
            height: tallySize.height)
        list.frame = NSRect(
            x: 0, y: Self.header, width: bounds.width, height: max(0, bounds.height - Self.header))
    }

    private static func size(of label: NSTextField) -> NSSize {
        let size = label.cell?.cellSize ?? label.intrinsicContentSize
        return NSSize(width: ceil(size.width), height: ceil(size.height))
    }

    /// The lane's ground, as tall as its cards (`ground`), and a ring
    /// round it while a card from another lane is over the lane (the
    /// web's `.board-col[data-drop-active]`).
    override func draw(_ dirtyRect: NSRect) {
        let ground = self.ground
        let path = NSBezierPath(roundedRect: ground, xRadius: 10, yRadius: 10)
        PaneColor.lane(.load()).setFill()
        path.fill()
        guard dropActive else { return }
        let ring = NSBezierPath(roundedRect: ground.insetBy(dx: 1, dy: 1), xRadius: 9, yRadius: 9)
        ring.lineWidth = 2
        NSColor.selection.setStroke()
        ring.stroke()
    }
}

/// A lane header's "+": the glyph, on a `surface_2` disc while the
/// pointer is over it (the SwiftUI side's `hoverCircle`).
final class LaneAddButton: NSView {
    static let side: CGFloat = 22
    var onClick: () -> Void = {}
    private let glyph = NSImageView()
    private var hovered = false {
        didSet { if hovered != oldValue { needsDisplay = true } }
    }
    private var pressed = false {
        didSet { if pressed != oldValue { needsDisplay = true } }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        let label = String(localized: "New Item")
        glyph.image = NSImage(systemSymbolName: "plus", accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        glyph.contentTintColor = .textSecondary
        glyph.imageScaling = .scaleNone
        addSubview(glyph)
        toolTip = label
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not built from a nib") }

    override func layout() {
        super.layout()
        glyph.frame = bounds
    }

    /// The glyph is drawing only: the press is the button's.
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func draw(_ dirtyRect: NSRect) {
        guard hovered || pressed else { return }
        (pressed ? PaneColor.navSelected(.load()) : PaneColor.shade(.load())).setFill()
        NSBezierPath(ovalIn: bounds).fill()
    }

    override var isHidden: Bool {
        didSet { if isHidden { hovered = false; pressed = false } }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override func mouseDown(with event: NSEvent) { pressed = true }

    override func mouseUp(with event: NSEvent) {
        guard pressed else { return }
        pressed = false
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick() }
    }

    override func accessibilityPerformPress() -> Bool {
        onClick()
        return true
    }
}

/// A card: the checkbox and the title, on three lines at most, with the
/// star at the far edge. The slot's last `cardGap` points are the gap
/// to the next card.
private final class BoardCard: NSView {
    /// From the lane's edge to the card's, either side.
    static let inset: CGFloat = 8
    static let radius: CGFloat = 8
    private static let pad: CGFloat = 10
    /// Above the title and below it.
    private static let padY: CGFloat = 8
    private static let checkSide: CGFloat = 22

    private let check = RowCheck()
    private let title = NSTextField(wrappingLabelWithString: "")
    private let star = NSImageView(image: StarArt.row)
    private var selected = false

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        star.setAccessibilityLabel(String(localized: "Starred"))
        title.font = .systemFont(ofSize: NSFont.smallSystemFontSize + 1)
        title.maximumNumberOfLines = 3
        title.lineBreakMode = .byWordWrapping
        title.cell?.truncatesLastVisibleLine = true
        title.isSelectable = false
        for view in [check, title, star] { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not built from a nib") }

    func show(_ row: ItemListRow, selected: Bool, toggle: @escaping (Bool) -> Void) {
        check.state = row.state
        check.onSelection = selected
        check.toggle = toggle
        title.stringValue = ItemTitle.shown(row.text)
        // A closed card's title reads as any other's: its lane says it
        // is done. An item with no title says so, in the secondary colour.
        title.textColor = row.text.isEmpty ? .textSecondary : NSColor.textPrimary
        star.isHidden = !row.starred
        if selected != self.selected {
            self.selected = selected
        }
        needsDisplay = true
        needsLayout = true
    }

    private var card: NSRect {
        NSRect(
            x: Self.inset, y: 0, width: max(0, bounds.width - Self.inset * 2),
            height: max(0, bounds.height - BoardView.cardGap))
    }

    override func layout() {
        super.layout()
        let card = card
        let line = ceil(title.font?.boundingRectForFont.height ?? 16)
        let top = card.minY + Self.padY
        let side = Self.checkSide
        // The 14 pt box on the first line's middle.
        check.frame = NSRect(
            x: card.minX + Self.pad - (side - 14) / 2, y: top + line / 2 - side / 2, width: side,
            height: side)
        var right = card.maxX - Self.pad
        if !star.isHidden {
            star.frame = NSRect(x: right - 13, y: top + line / 2 - 6.5, width: 13, height: 13)
            right = star.frame.minX - 6
        }
        let left = card.minX + Self.pad + 15 + 8
        let width = max(0, right - left)
        let wanted = title.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 1000)).height ?? line
        let height = min(ceil(wanted), card.maxY - Self.padY - top)
        title.frame = NSRect(x: left, y: top, width: width, height: max(0, height))
    }

    /// The card's ground (`surface_card`), a faint border all round
    /// and a stronger line along the bottom (the web's `.row.row-card`).
    /// Selected, the card is the row's selection underneath, with no
    /// border of its own. On Glass the card has no outline: a small
    /// soft shadow under it instead (`ShadowToken.card`), which the
    /// room round the card in its row has space for.
    override func draw(_ dirtyRect: NSRect) {
        guard !selected else { return }
        if ThemePreference.load() == .glass {
            let token = ShadowToken.card
            let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let shadow = NSShadow()
            shadow.shadowColor = dark
                ? token.nsColor.withAlphaComponent(ShadowToken.cardDarkAlpha) : token.nsColor
            shadow.shadowBlurRadius = token.blur / 2
            // An `NSShadow`'s offset is y up whatever the view's flip.
            shadow.shadowOffset = NSSize(width: 0, height: -token.y)
            NSGraphicsContext.saveGraphicsState()
            shadow.set()
            NSColor.surfaceCard.setFill()
            NSBezierPath(roundedRect: card, xRadius: Self.radius, yRadius: Self.radius).fill()
            NSGraphicsContext.restoreGraphicsState()
            return
        }
        let rect = card.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: Self.radius, yRadius: Self.radius)
        NSColor.surfaceCard.setFill()
        path.fill()
        path.lineWidth = 1
        NSColor.borderSubtle.setStroke()
        path.stroke()
        // The bottom line: the same outline again in `border`, cut to
        // the card's lower edge and corners. Flipped or not, the
        // bottom is the edge further down the screen.
        let depth = Self.radius
        let strip = NSRect(
            x: card.minX, y: isFlipped ? card.maxY - depth : card.minY, width: card.width, height: depth)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: strip).addClip()
        NSColor.border.setStroke()
        path.stroke()
        NSGraphicsContext.restoreGraphicsState()
    }
}
