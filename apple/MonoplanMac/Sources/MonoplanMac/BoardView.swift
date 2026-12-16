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
// First pass. Not here yet, all in the web's: hiding lanes, the saved
// default view, the keyboard between lanes, and the item panel as a
// lane's capture page (a lane's new-card row adds on Return alone).

import AppKit
import MonoplanCore
import MonoplanDnd
import MonoplanDndCore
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

    /// The web's `CARD_HEIGHT` less its footer, which these cards do
    /// not have yet, and its `CARD_GAP`.
    static let cardHeight: CGFloat = 64
    static let cardGap: CGFloat = 6
    static let laneWidth: CGFloat = 280
    static let laneGap: CGFloat = 10
    static let margin: CGFloat = 12

    /// What is shown: a change of it is another list's board.
    let surface: Surface
    let lanes: [BoardLane]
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
        private var lanes: [Lane] = []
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

        init(_ parent: BoardView) {
            self.parent = parent
        }

        func build(_ strip: BoardStrip) {
            self.strip = strip
            lanes = BoardView.states.map { state in
                var config = DndConfig()
                config.itemHeight = BoardView.cardHeight
                config.placeholderGap = BoardView.cardGap
                config.bottomPadding = 8
                config.clearOnBlankClick = true
                // Done is by time: its cards drag out, never about.
                config.reorder = state != .done
                let list = DndListView(config: config)
                list.dataSource = self
                list.delegate = self
                list.selectionInset = BoardCard.inset
                list.selectionRadius = BoardCard.radius
                list.selectionColor = PaneColor.rowSelected
                list.dormantSelectionColor = PaneColor.rowSelectedInactive
                list.placeholderColor = PaneColor.dropSlot
                list.dragBackgroundColor = PaneColor.list
                var addRow: ItemAddRow?
                if state != .done {
                    let row = ItemAddRow(edge: BoardCard.inset + 10)
                    row.commit = { [weak self] text, _, _ in self?.parent.add(text, state) }
                    row.leave = { [weak list] toLastRow in
                        guard let list else { return }
                        list.window?.makeFirstResponder(list)
                        if toLastRow { list.perform(.selectOnlyLast) }
                    }
                    list.setTrailer(row, height: 32)
                    addRow = row
                }
                let view = BoardLaneView(title: ItemPanel.statusLabel(state), list: list)
                return Lane(state: state, view: view, list: list, addRow: addRow)
            }
            strip.lanes = lanes.map(\.view)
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
            take(next.lanes, animated: !moved)
            if moved {
                for lane in lanes { lane.list.scrollToTop() }
                strip?.scrollToStart()
            }

            guard next.selected != synced || moved else { return }
            synced = next.selected
            if let id = next.selected, let at = lanes.firstIndex(where: { $0.rows.contains { $0.id == id } }) {
                for (i, lane) in lanes.enumerated() where i != at { clear(lane.list) }
                let list = lanes[at].list
                if list.selectedKeys != [id] {
                    list.model.selection.setSelectedKeys([id])
                    list.render()
                    list.scrollToKey(id)
                    strip?.reveal(lanes[at].view)
                }
            } else if lanes.reduce(0, { $0 + $1.list.selectedKeys.count }) == 1 || moved {
                for lane in lanes { clear(lane.list) }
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
            return lanes.first { $0.view.convert($0.view.bounds, to: nil).contains(windowPoint) }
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
            parent.drop?.moved(windowPoint, list.window)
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
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    /// Bring a lane wholly into view, with the board's margin beside it.
    func reveal(_ lane: BoardLaneView) {
        content.scrollToVisible(lane.frame.insetBy(dx: -BoardView.margin, dy: 0))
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
        clip.scroll(to: NSPoint(x: x, y: 0))
        scroll.reflectScrolledClipView(clip)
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

    var count = 0 {
        didSet {
            tally.stringValue = count.formatted()
            // Its width is the number's.
            needsLayout = true
        }
    }

    /// Another lane's drag is over this one.
    var dropActive = false {
        didSet { if dropActive != oldValue { needsDisplay = true } }
    }

    init(title: String, list: DndListView) {
        self.list = list
        super.init(frame: .zero)
        name.stringValue = title
        name.font = .systemFont(ofSize: NSFont.smallSystemFontSize + 1)
        name.textColor = PaneColor.rowText
        name.lineBreakMode = .byTruncatingTail
        // The name's font; only the colour sets it apart.
        tally.font = name.font
        tally.textColor = .tertiaryLabelColor
        tally.stringValue = "0"
        for view in [name, tally, list] { addSubview(view) }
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
        // The cell's size, not the label's intrinsic one: that one
        // leaves out the cell's 2 pt each side, and a label that wide
        // truncates.
        let nameSize = Self.size(of: name)
        let tallySize = Self.size(of: tally)
        let mid = Self.header / 2 - 2
        let room = max(0, bounds.width - 12 - 6 - tallySize.width - 12)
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

    /// The lane's ground, and a ring while a card from another lane is
    /// over it (the web's `.board-col[data-drop-active]`).
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10)
        PaneColor.boardLane.setFill()
        path.fill()
        guard dropActive else { return }
        let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 9, yRadius: 9)
        ring.lineWidth = 2
        PaneColor.rowSelected.setStroke()
        ring.stroke()
    }
}

/// A card: the checkbox and the title, on two lines at most, with the
/// star at the far edge. The slot's last `cardGap` points are the gap
/// to the next card.
private final class BoardCard: NSView {
    /// From the lane's edge to the card's, either side.
    static let inset: CGFloat = 8
    static let radius: CGFloat = 8
    private static let pad: CGFloat = 10
    private static let checkSide: CGFloat = 22

    private let check = RowCheck()
    private let title = NSTextField(wrappingLabelWithString: "")
    private let star = NSImageView(image: StarArt.row)
    private var selected = false

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        star.setAccessibilityLabel(String(localized: "Starred"))
        title.font = .systemFont(ofSize: NSFont.systemFontSize)
        title.maximumNumberOfLines = 2
        title.lineBreakMode = .byWordWrapping
        title.cell?.truncatesLastVisibleLine = true
        title.isSelectable = false
        for view in [check, title, star] { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not built from a nib") }

    func show(_ row: ItemListRow, selected: Bool, toggle: @escaping (Bool) -> Void) {
        check.state = row.state
        check.toggle = toggle
        title.stringValue = ItemTitle.shown(row.text)
        // A closed card reads as done with, as a Done row does.
        title.textColor = row.state == .done || row.state == .cancelled || row.text.isEmpty
            ? .secondaryLabelColor : PaneColor.rowText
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
        let top = card.minY + Self.pad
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
        let height = min(ceil(wanted), card.maxY - Self.pad - top)
        title.frame = NSRect(x: left, y: top, width: width, height: max(0, height))
    }

    /// The card's ground and its border. Selected, the ground is the
    /// row's selection underneath.
    override func draw(_ dirtyRect: NSRect) {
        let rect = card.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: Self.radius, yRadius: Self.radius)
        if !selected {
            PaneColor.list.setFill()
            path.fill()
        }
        path.lineWidth = 1
        PaneColor.cardBorder.setStroke()
        path.stroke()
    }
}
