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
// A new card is typed in a draft card (`BoardDraftCard` in the lane's
// `DraftSlot`, the list's draft row's behaviour): an open lane's "+"
// opens one over its first card, N one below the lane's selected card
// (over its first with none), ↓ on its last card one at its end. Its
// items go straight above the list's next open item after that place,
// whatever lane that is in (`open`), so the other lanes' cards keep
// their places and a run made by Return keeps its order. No other card
// is typed in.
//
// Not here yet, in the web's: the saved default view.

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

    /// A lane's list's identifier: how a paste finds the lane that has
    /// the keyboard (a card selected in it, or its blank ground clicked).
    static func laneIdentifier(_ state: ItemState) -> NSUserInterfaceItemIdentifier {
        NSUserInterfaceItemIdentifier("board.lane.\(states.firstIndex(of: state) ?? 0)")
    }

    /// The lane `responder` is in, if it is in one.
    static func lane(of responder: NSResponder?) -> ItemState? {
        var view = responder as? NSView
        while let at = view {
            if let state = states.first(where: { laneIdentifier($0) == at.identifier }) { return state }
            view = at.superview
        }
        return nil
    }

    /// Three lines of the card's title, its padding above and below,
    /// and `cardGap`. The web's `CARD_GAP`.
    static let cardHeight: CGFloat = 68
    static let cardGap: CGFloat = 6
    /// Empty space under a lane's last row.
    static let listFoot: CGFloat = 8
    static let laneWidth: CGFloat = 240
    /// A card's corners, for what is drawn to match one (the notes'
    /// file cards).
    static let cardRadius = BoardCard.radius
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
    /// A double-click on a row: its title is edited in the panel
    /// (`MainWindowModel.editTitle`), not in the row.
    var editTitle: (ItemListRow) -> Void = { _ in }
    /// The cards selected, lane by lane, on each change of them.
    let selectedCount: ([ItemListRow]) -> Void
    let toggle: (ItemListRow, Bool) -> Void
    /// Cards of one lane were dropped into the lane `state`, above its
    /// card `before` (nil: at its end).
    let move: ([String], ItemState, String?) -> Void
    /// The list's Open order, every lane's open cards in it: where a
    /// lane's draft places its items (`DraftSlot`).
    let open: [String]
    /// A lane's draft card, as it is typed and when it ends: the lane
    /// of the state given.
    let capture: (ItemState) -> DraftCapture
    /// "Hide" was picked from a lane's menu.
    let hide: (ItemState) -> Void
    let menu: ([ItemListRow]) -> [AgendaTable.RowAction?]
    var drop: ItemListDrop?
    /// As `ItemList.reveals`.
    var reveals = 0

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
        private var counted: [String] = []
        /// Cards a drop moved: selected in their lane once they are
        /// there.
        private var landing: (state: ItemState, ids: [String])?
        /// Waiting for the button to come up before bringing the
        /// pressed card's lane into view (`revealAfterPress`).
        private var upMonitor: Any?
        /// The press became a drag: nothing to bring into view.
        private var dragged = false
        /// Height of the last selected card across consecutive empty lanes.
        private var gapMidY: CGFloat?
        /// The last `reveals` seen; nil before the first update.
        private var seenReveals: Int?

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
                list.identifier = BoardView.laneIdentifier(state)
                list.dataSource = self
                list.delegate = self
                list.selectionInset = BoardCard.inset
                list.selectionRadius = BoardCard.radius
                list.applyTokens(ground: ThemePreference.load() == .glass ? .surfaceCardGlass : .surfaceCard)
                // A selected card is one solid surface, no outline (the
                // web's `[aria-selected] .row.row-card`).
                let view = BoardLaneView(title: ItemPanel.statusLabel(state), list: list)
                // Done has no "+": a card is not made done.
                if state != .done {
                    // The header's "+": a draft card over the lane's
                    // first card, the keyboard in it, the lane brought
                    // wholly into view.
                    view.add = { [weak self, weak view] place in
                        guard let self, let view else { return }
                        self.openDraft(in: view, state: state, place)
                    }
                    let slot = view.makeSlot(state: state)
                    // The draft takes the board's selection: the panel
                    // is its item's page.
                    slot.opening = { [weak self] in
                        guard let self else { return }
                        for lane in self.lanes { self.clear(lane.list) }
                        self.count()
                    }
                    slot.selectRow = { [weak self, weak list] key in
                        guard let self, let list else { return }
                        for lane in self.lanes where lane.list !== list { self.clear(lane.list) }
                        list.model.selection.setSelectedKeys([key])
                        list.render()
                        list.scrollToKey(key)
                        self.told()
                    }
                }
                view.hide = { [weak self] in self?.parent.hide(state) }
                // The last lane showing stays.
                view.canHide = { [weak self] in (self?.showing.count ?? 0) > 1 }
                return Lane(state: state, view: view, list: list)
            }
            hidden = parent.hidden
            strip.lanes = showing.map(\.view)
        }

        // MARK: The model's state, shown

        func apply(_ next: BoardView) {
            quiet = true
            defer {
                quiet = false
                if lanes.flatMap(\.list.selectedKeys) != counted {
                    DispatchQueue.main.async { [weak self] in self?.count() }
                }
            }
            let moved = surface != next.surface
            // A draft card typed in the last list is that list's card.
            if moved { for lane in lanes { lane.view.slot?.flush() } }
            parent = next
            for lane in lanes { lane.view.slot?.capture = next.capture(lane.state) }
            surface = next.surface
            if next.hidden != hidden { hide(next.hidden, telling: !moved) }
            take(next.lanes, animated: !moved)
            if moved {
                for lane in lanes { lane.list.scrollToTop() }
                strip?.scrollToStart()
                gapMidY = nil
                // A newly opened board can be entirely empty. Give the
                // keyboard a starting lane once the strip is in its window.
                DispatchQueue.main.async { [weak self] in
                    guard let self, let window = self.strip?.window,
                          window.firstResponder == nil || window.firstResponder === window else { return }
                    let lane = self.showing.first { !$0.list.selectedKeys.isEmpty } ?? self.showing.first
                    window.makeFirstResponder(lane?.list)
                }
            }

            if let seen = seenReveals, next.reveals != seen, !moved, let id = next.selected, id == synced,
               let lane = showing.first(where: { $0.rows.contains { $0.id == id } }) {
                lane.list.scrollToKey(id)
                strip?.reveal(lane.view, animated: true)
            }
            seenReveals = next.reveals

            guard next.selected != synced || moved else { return }
            let at = next.selected.flatMap { id in
                lanes.firstIndex { lane in !hidden.contains(lane.state) && lane.rows.contains { $0.id == id } }
            }
            // An item not on the board yet (a draft's, its create back
            // before the rows that hold it) is looked for again with
            // the next rows.
            if next.selected == nil || at != nil { synced = next.selected }
            if let id = next.selected, let at {
                for (i, lane) in lanes.enumerated() where i != at { clear(lane.list) }
                let list = lanes[at].list
                if list.selectedKeys != [id] {
                    list.model.selection.setSelectedKeys([id])
                    list.render()
                    list.scrollToKey(id, animated: !moved)
                    strip?.reveal(lanes[at].view, animated: false)
                }
            } else if lanes.reduce(0, { $0 + $1.list.selectedKeys.count }) == 1 || moved {
                for lane in lanes { clear(lane.list) }
            }
        }

        /// The lanes on the strip are all but these. A lane going off it
        /// gives up its selection and its draft card, whose item is
        /// added first. `telling`: the model hears of a
        /// selection lost (not when the board is another list's now).
        private func hide(_ next: [ItemState], telling: Bool) {
            var deselected = false
            for lane in lanes where next.contains(lane.state) && !hidden.contains(lane.state) {
                lane.view.slot?.flush()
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
            // Lanes whose draft's items are among their cards now: their
            // cards take the drafts' places without sliding.
            var landed: Set<ItemState> = []
            for i in lanes.indices {
                let rows = next.first { $0.state == lanes[i].state }?.rows ?? []
                guard rows != lanes[i].rows else { continue }
                changed = true
                if lanes[i].view.slot?.take(rows.map(\.id)) == true { landed.insert(lanes[i].state) }
                lanes[i].rows = rows
                lanes[i].view.count = rows.count
            }
            guard changed else { return }
            // The lookup first: a card a lane gains is configured as
            // its list takes the order.
            rows = [:]
            for lane in lanes {
                for row in lane.rows { rows[row.id] = row }
            }
            for lane in lanes {
                let swapped = landed.contains(lane.state)
                lane.list.setOrder(lane.rows.map(\.id), animated: animated && !swapped)
                lane.list.reloadRows()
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

        /// A draft in the lane `view`: over its first card (`top`),
        /// below a card of it, or after its last (`end`; a card not in
        /// the lane reads as the top). Its items go straight above the
        /// list's next open item after that place, whatever lane that is
        /// in; an empty lane's top is the list's top, its end the list's
        /// end. The lane comes wholly into view.
        fileprivate func openDraft(in view: BoardLaneView, state: ItemState, _ place: DraftPlace) {
            guard let slot = view.slot, let lane = lanes.first(where: { $0.state == state }) else { return }
            let cards = lane.rows.map(\.id)
            let open = parent.open
            let next = { (id: String) -> String? in
                open.firstIndex(of: id).flatMap { $0 + 1 < open.count ? open[$0 + 1] : nil }
            }
            var above = cards.first
            var before = cards.first ?? open.first
            switch place {
            case .top:
                break
            case .after(let id):
                if let at = cards.firstIndex(of: id) {
                    above = at + 1 < cards.count ? cards[at + 1] : nil
                    before = next(id)
                }
            case .end:
                above = nil
                before = cards.last.flatMap(next)
            }
            if slot.open(above: above, before: before) { strip?.reveal(view, animated: true) }
        }

        /// ↓ on a lane's last card: a draft at its end, in an open lane.
        func dndListNavigatePastEnd(_ list: DndListView) -> Bool {
            guard let lane = lane(of: list), lane.view.slot != nil else { return false }
            openDraft(in: lane.view, state: lane.state, .end)
            return true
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
        func dndList(_ list: DndListView, didDoubleClick key: String) {
            guard let row = rows[key] else { return }
            parent.editTitle(row)
        }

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
            let height = BoardView.cardHeight
            let midY = from.rows.firstIndex { from.list.selectedKeys.contains($0.id) }.map {
                (CGFloat($0) + 0.5) * height - from.list.model.viewport.scrollTop
            } ?? (from.rows.isEmpty ? gapMidY : nil)
            gapMidY = target.rows.isEmpty ? midY : nil
            let was = quiet
            quiet = true
            for lane in self.lanes where lane.list !== target.list { clear(lane.list) }
            if !target.rows.isEmpty {
                let index = midY.map { Int(($0 + target.list.model.viewport.scrollTop) / height) } ?? 0
                let id = target.rows[max(0, min(index, target.rows.count - 1))].id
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
            let keys = lanes.flatMap(\.list.selectedKeys)
            guard keys != counted else { return }
            counted = keys
            parent.selectedCount(keys.compactMap { rows[$0] })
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
        // N: below the lane's topmost selected card (the web's
        // `getSelectionTop`), at its top with none; from Done, at the
        // top of the first open lane.
        if plain, event.charactersIgnoringModifiers?.lowercased() == "n",
           let lane = lanes.first(where: { $0.list === window?.firstResponder }) {
            if let add = lane.add {
                add(lane.list.model.selection.top.map { .after($0) } ?? .top)
                return
            }
            if let add = lanes.compactMap(\.add).first {
                add(.top)
                return
            }
        }
        if plain, let key = event.specialKey, key == .leftArrow || key == .rightArrow,
           arrow(key == .leftArrow ? -1 : 1) {
            return
        }
        super.keyDown(with: event)
    }

    /// A press on the board's own ground, or a lane's: the keyboard
    /// leaves a draft card being typed in, which settles it.
    override func mouseDown(with event: NSEvent) {
        if let editor = window?.firstResponder as? NSTextView, let field = editor.delegate as? NSView,
           field.isDescendant(of: self) {
            window?.makeFirstResponder(nil)
        }
        super.mouseDown(with: event)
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

/// Where a lane's draft opens.
enum DraftPlace {
    /// Over the lane's first card.
    case top
    /// Below this card of the lane.
    case after(String)
    /// After the lane's last card.
    case end
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// One lane: its name and how many cards it holds, over its list.
final class BoardLaneView: NSView {
    private static let header: CGFloat = 36
    private let name = NSTextField(labelWithString: "")
    private let tally = NSTextField(labelWithString: "")
    fileprivate let list: DndListView
    /// The "+" at the header's far edge, while the pointer is over the
    /// lane and the lane takes new items (`add`).
    private let plus = LaneAddButton()

    /// Begin a new item in this lane, at the place given. Nil on Done,
    /// which has no "+".
    var add: ((DraftPlace) -> Void)? {
        didSet { syncPlus() }
    }

    /// The lane's draft card (`DraftSlot`); nil on Done.
    private(set) var slot: DraftSlot?
    private var draftHeight: CGFloat { slot?.height ?? 0 }
    private var drafting: Bool { slot?.isOpen ?? false }

    /// The lane takes new cards in the state given: its draft, a card
    /// to type in, and each title sent shown as the card it will be.
    func makeSlot(state: ItemState) -> DraftSlot {
        let slot = DraftSlot(
            list: list, heldHeight: BoardView.cardHeight,
            makeEditor: { BoardDraftCard(state: state) },
            makeHeld: { [weak list] text, selected in
                let card = BoardCard()
                card.show(
                    ItemListRow(id: "", workspace: nil, text: text, state: state), selected: selected,
                    toggle: { _ in })
                guard let list else { return card }
                return DraftHeld(content: card, selected: selected, list: list)
            })
        // The ground is as tall as the cards and the draft.
        slot.resized = { [weak self] in
            self?.syncPlus()
            self?.needsDisplay = true
        }
        self.slot = slot
        return slot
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
            syncPlus()
            // Its width is the number's, and the ground's height the cards'.
            needsLayout = true
            needsDisplay = true
        }
    }

    /// Another lane's drag is over this one.
    var dropActive = false {
        didSet { if dropActive != oldValue { needsDisplay = true } }
    }

    /// What the ground covers: the header and the cards under it (with
    /// the draft card and the list's foot), not the whole column, and
    /// never past it. One card more while another lane's drag shows its
    /// slot here. The view itself stays the column's height, so a drop
    /// anywhere under the cards still lands in the lane.
    private var ground: NSRect {
        let slot: CGFloat = dropActive && add != nil ? BoardView.cardHeight : 0
        let cards = CGFloat(count) * BoardView.cardHeight + slot + draftHeight + BoardView.listFoot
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
        list.onFocusChange = { [weak self] focused in
            self?.listFocused = focused
            self?.syncPlus()
            self?.needsDisplay = true
        }
        plus.isHidden = true
        plus.onClick = { [weak self] in self?.add?(.top) }
    }

    private var listFocused = false
    private var emptyFocus: Bool { listFocused && count == 0 && !drafting }

    private func syncPlus() {
        plus.isHidden = !((hovered || emptyFocus) && add != nil)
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
        // The draft card is in the list, among the cards.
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
        PaneColor.lane(.load(), dark: effectiveAppearance.isDark).setFill()
        path.fill()
        guard dropActive || emptyFocus else { return }
        let ring = NSBezierPath(roundedRect: ground.insetBy(dx: 1, dy: 1), xRadius: 9, yRadius: 9)
        ring.lineWidth = 2
        // A pale selection is lost as a line on the page.
        (dropActive && !TintStore.shared.tint.paleSelection ? NSColor.selection : .accent).setStroke()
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
/// star at the far edge. A closed card (the Done lane's) has no
/// checkbox: its title starts at the card's edge, on two lines, and the
/// third says when it was closed, after a small tick or cross
/// (`StampGlyph`), as the web's Done cards do in the footer. The slot's last `cardGap` points are the gap
/// to the next card.
private final class BoardCard: NSView {
    /// From the lane's edge to the card's, either side.
    static let inset: CGFloat = 8
    static let radius: CGFloat = 8
    static let pad: CGFloat = 10
    /// Above the title and below it.
    static let padY: CGFloat = 8
    private static let checkSide: CGFloat = 22

    private let check = RowCheck()
    private let glyph = StampGlyph()
    private let title = NSTextField(wrappingLabelWithString: "")
    private let stamp = NSTextField(labelWithString: "")
    private let star = NSImageView(image: StarArt.row)
    /// An open card's date, at its foot where a closed card has its stamp.
    private let when = WhenPill()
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
        stamp.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        stamp.textColor = .textSecondary
        stamp.lineBreakMode = .byTruncatingTail
        for view in [check, title, glyph, stamp, when, star] { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not built from a nib") }

    func show(_ row: ItemListRow, selected: Bool, toggle: @escaping (Bool) -> Void) {
        check.state = row.state
        check.onSelection = selected
        check.toggle = toggle
        check.isHidden = row.state.isClosed
        title.stringValue = ItemTitle.shown(row.text)
        // A closed card's title reads as any other's: its lane says it
        // is done. An item with no title says so, in the secondary colour.
        title.textColor = row.text.isEmpty ? .textSecondary : NSColor.textPrimary
        star.isHidden = !row.starred
        stamp.stringValue = row.stamp ?? ""
        stamp.isHidden = (row.stamp ?? "").isEmpty
        glyph.cancelled = row.state == .cancelled
        glyph.isHidden = stamp.isHidden
        when.show(row.state.isClosed ? nil : row.when)
        title.maximumNumberOfLines = stamp.isHidden && when.isHidden ? 3 : 2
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
        // The 14 pt box on the first line's middle. Hidden, it has no
        // frame either: `RowCheck` answers clicks by its frame.
        check.frame = check.isHidden ? .zero : NSRect(
            x: card.minX + Self.pad - (side - 14) / 2, y: top + line / 2 - side / 2, width: side,
            height: side)
        var right = card.maxX - Self.pad
        if !star.isHidden {
            star.frame = NSRect(x: right - 13, y: top + line / 2 - 6.5, width: 13, height: 13)
            right = star.frame.minX - 6
        }
        let left = card.minX + Self.pad + (check.isHidden ? 0 : 15 + 5)
        let width = max(0, right - left)
        let wanted = title.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 1000)).height ?? line
        let height = min(ceil(wanted), card.maxY - Self.padY - top)
        title.frame = NSRect(x: left, y: top, width: width, height: max(0, height))
        if !stamp.isHidden {
            // At the same place whatever the title's length, so the
            // lane's stamps line up card to card.
            // The line's whole width: alone on it, the stamp needs no
            // measuring (a measured width came out short and clipped it).
            // After the glyph, which starts at the title's left edge.
            // Held to the card's foot, 6 pt off its edge, not centred on
            // the third line: there it touched a two-line title above.
            let height = ceil(stamp.font?.boundingRectForFont.height ?? 14)
            let side = StampGlyph.side
            let foot = card.maxY - 6 - height
            glyph.frame = NSRect(
                x: card.minX + Self.pad, y: foot + (height - side) / 2, width: side, height: side)
            let start = glyph.frame.maxX + 1
            stamp.frame = NSRect(
                x: start, y: foot, width: max(0, right - start), height: height)
        }
        if !when.isHidden {
            // Where the stamp goes, from the box's left edge, at the foot.
            let size = when.intrinsicContentSize
            when.frame = NSRect(
                x: card.minX + Self.pad, y: card.maxY - 6 - size.height,
                width: min(size.width, max(0, right - card.minX - Self.pad)), height: size.height)
        }
    }

    /// The card's ground (`surface_card`), a faint border all round
    /// and a stronger line along the bottom (the web's `.row.row-card`).
    /// Selected, the card is the row's selection underneath, with no
    /// border of its own. On Glass the card has no outline: a small
    /// soft shadow under it instead (`ShadowToken.card`), which the
    /// room round the card in its row has space for.
    override func draw(_ dirtyRect: NSRect) {
        guard !selected else { return }
        Self.drawGround(card, in: self)
    }

    /// A card's ground, in `view`: the draft card's too.
    static func drawGround(_ card: NSRect, in view: NSView) {
        if ThemePreference.load() == .glass {
            let token = ShadowToken.card
            let dark = view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let shadow = NSShadow()
            shadow.shadowColor = dark
                ? token.nsColor.withAlphaComponent(ShadowToken.cardDarkAlpha) : token.nsColor
            shadow.shadowBlurRadius = token.blur / 2
            // An `NSShadow`'s offset is y up whatever the view's flip.
            shadow.shadowOffset = NSSize(width: 0, height: -token.y)
            // `surface_card_glass`: opaque, and in dark a cool grey a
            // few shades brighter than the lane, where `surface_card`
            // was darker.
            NSGraphicsContext.saveGraphicsState()
            shadow.set()
            NSColor.surfaceCardGlass.setFill()
            NSBezierPath(roundedRect: card, xRadius: radius, yRadius: radius).fill()
            NSGraphicsContext.restoreGraphicsState()
            return
        }
        let rect = card.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        NSColor.surfaceCard.setFill()
        path.fill()
        path.lineWidth = 1
        NSColor.borderSubtle.setStroke()
        path.stroke()
        // The bottom line: the same outline again in `border`, cut to
        // the card's lower edge and corners. Flipped or not, the
        // bottom is the edge further down the screen.
        let depth = radius
        let strip = NSRect(
            x: card.minX, y: view.isFlipped ? card.maxY - depth : card.minY, width: card.width, height: depth)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: strip).addClip()
        NSColor.border.setStroke()
        path.stroke()
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// The small tick (or cross, for a cancelled card) before a closed
/// card's stamp, in the stamp's ink. Display only.
private final class StampGlyph: NSView {
    static let side: CGFloat = 12

    var cancelled = false {
        didSet {
            guard cancelled != oldValue else { return }
            describe()
            needsDisplay = true
        }
    }

    /// The strokes are in y-down units (`CheckGlyph`).
    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        describe()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not built from a nib") }

    private func describe() {
        setAccessibilityLabel(cancelled ? String(localized: "Cancelled") : String(localized: "Done"))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.addPath(CheckGlyph(cancelled: cancelled).path(in: bounds).cgPath)
        context.setLineWidth(CheckGlyph.style(Self.side).lineWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setStrokeColor(NSColor.textSecondary.cgColor)
        context.strokePath()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// The card a new item is typed in (`spec/board.md` "Client (macOS)"),
/// in a lane's `DraftSlot`: a card's ground and open box, and a title
/// field that wraps. Never shorter than a card, and as tall as a long
/// title needs.
private final class BoardDraftCard: NSView, NSTextFieldDelegate, DraftEditor, DraftTitled {
    var resized: () -> Void = {}
    var typed: (String) -> Void = { _ in }
    var finished: (String, DraftEditorEnd) -> Void = { _, _ in }

    private let state: ItemState
    private let field = DraftField(wrappingLabelWithString: "")
    /// The slot's height: the card and the gap under it.
    private(set) var height: CGFloat = BoardView.cardHeight

    override var isFlipped: Bool { true }

    init(state: ItemState) {
        self.state = state
        super.init(frame: .zero)
        field.font = .systemFont(ofSize: NSFont.smallSystemFontSize + 1)
        field.textColor = .textPrimary
        field.isEditable = true
        field.isSelectable = true
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.lineBreakMode = .byWordWrapping
        field.maximumNumberOfLines = 0
        field.cell?.wraps = true
        field.cell?.isScrollable = false
        field.placeholderAttributedString = NSAttributedString(
            string: String(localized: "New Item"),
            attributes: [.foregroundColor: NSColor.textMuted, .font: field.font as Any])
        field.delegate = self
        addSubview(field)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not built from a nib") }

    func focus() {
        window?.makeFirstResponder(field)
    }

    func clear() {
        field.stringValue = ""
        measure()
    }

    /// The title as it would be sent: trimmed, its line breaks spaces.
    var title: String {
        field.stringValue
            .components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var card: NSRect {
        NSRect(
            x: BoardCard.inset, y: 0, width: max(0, bounds.width - BoardCard.inset * 2),
            height: max(0, bounds.height - BoardView.cardGap))
    }

    private var line: CGFloat { ceil(field.font?.boundingRectForFont.height ?? 16) }

    /// The title's column: a card's, with no star to make room for.
    private var column: (x: CGFloat, width: CGFloat) {
        let left = card.minX + BoardCard.pad + 15 + 5
        return (left, max(0, card.maxX - BoardCard.pad - left))
    }

    /// As tall as the title needs, a card's height at least.
    private func measure() {
        let width = column.width
        guard width > 4, let font = field.font else { return }
        // The cell keeps 2 pt each side of its text.
        let text = field.stringValue.isEmpty ? " " : field.stringValue
        let size = (text as NSString).boundingRect(
            with: NSSize(width: width - 4, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
        let wanted = max(BoardView.cardHeight, ceil(size.height) + BoardCard.padY * 2 + BoardView.cardGap)
        guard wanted != height else { return }
        height = wanted
        resized()
    }

    override func layout() {
        super.layout()
        let column = column
        field.frame = NSRect(
            x: column.x, y: BoardCard.padY, width: column.width,
            height: max(0, card.maxY - BoardCard.padY * 2))
        measure()
    }

    override func draw(_ dirtyRect: NSRect) {
        BoardCard.drawGround(card, in: self)
        // A card's 14 pt box on the first line's middle, as drawing only.
        let mid = BoardCard.padY + line / 2
        ItemCheckArt.drawRowBox(
            state, in: NSRect(x: card.minX + BoardCard.pad, y: mid - 7, width: 14, height: 14))
    }

    /// Anywhere on the card is its field.
    override func mouseDown(with event: NSEvent) {
        focus()
    }

    // MARK: NSTextFieldDelegate

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            finished(title, .returned)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            finished(title, .escaped)
            return true
        case #selector(NSResponder.moveUp(_:)):
            guard title.isEmpty else { return false }
            finished("", .up)
            return true
        default:
            return false
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        measure()
        typed(title)
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        finished(title, .left(DraftRow.press(in: window)))
    }
}

/// The draft card's field: its editor draws no ground of its own, the
/// card's shows.
private final class DraftField: NSTextField {
    override func becomeFirstResponder() -> Bool {
        let took = super.becomeFirstResponder()
        if took { (currentEditor() as? NSTextView)?.drawsBackground = false }
        return took
    }
}
