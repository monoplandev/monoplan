// A list's rows, Starred's, Assigned's and Done's, on `DndListView` (`apple/MonoplanDnd`,
// the web's list component on AppKit): several rows selected at once,
// dragged to reorder, moved with ⌘↑ / ⌘↓ (spec/mac-dnd-plan.md). The
// other lenses are still SwiftUI lists, and the Calendar a table.
//
// A list that takes new items has a draft row on demand (`DraftSlot`,
// `DraftRow`: the web's draft row): plain N opens one below the topmost
// selected row (over the first with none; an Inbox's at its end, a
// queue), ↓ past the last row or a press on the resting row after it
// (`DraftRest`, always there) one at the end.
//
// A row is AppKit throughout: the labels, the hairline, and the
// checkbox and star as AppKit drawings of the ones the rest of the app
// has (`ItemCheckArt.drawRowBox`, `StarArt.row`). They were hosted
// SwiftUI views until 2026-11-20; a jump down a list recycles a
// windowful of rows in a frame or two, and the hosting views made that
// drop frames. Only the checkbox takes its own clicks; a press anywhere
// else on the row selects or drags it.

import AppKit
import MonoplanCore
import MonoplanDnd
import MonoplanDndCore
import MonoplanMacKit
import SwiftUI

/// One row as the list draws it.
struct ItemListRow: Equatable {
    let id: String
    /// The workspace the item lives in; nil is Home.
    let workspace: String?
    let text: String
    var state: ItemState
    /// The star at the row's far edge, or after the text when the
    /// small print has the edge.
    var starred = false
    /// Small print at the row's far edge (where the item lives).
    var note: String?
    /// Drawn in the secondary colour (a done row in Starred).
    var muted = false
    /// Small print before the text (when a Done row entered Done).
    var stamp: String?
    /// The item's planned date: an open row shows it after its title
    /// (`WhenPill`).
    var when: String?
}

/// What a Calendar day's row for a new item tells its owner
/// (`AgendaTable`). The item panel shows the item being typed
/// (`ItemCapture`), so the owner hears of the row as it goes, not only
/// of the item at the end. A list's and a lane's draft is `DraftCapture`.
struct ItemListCapture {
    /// The row took the keyboard.
    let began: () -> Void
    /// Its text, as typed.
    let typed: (String) -> Void
    /// The text is an item: by Return (`chained`, the row keeps the
    /// keyboard) or by the keyboard leaving, `click` being the press
    /// that took it (in the window's coordinates) if one did, `escaped`
    /// when Escape sent it away.
    let submitted: (String, _ chained: Bool, _ click: NSPoint?, _ escaped: Bool) -> Void
    /// The row was left with nothing typed, by Escape (`cancelled`) or
    /// the keyboard going elsewhere.
    let ended: (_ cancelled: Bool, _ click: NSPoint?) -> Void
    /// Counts the submitted items now in the rows: on a change, the
    /// row lets go of the text it was holding for one.
    let settled: Int
}

/// A drag of the list's rows over what lies outside it: the sidebar's
/// rows take them (`SidebarDrops`). Points are the window's.
/// An item closed (done or cancelled) or reopened from this window,
/// for `ItemList.closes`. `serial` counts up across the window.
struct ItemListClose: Equatable {
    let serial: Int
    let id: String
    let closed: Bool
}

struct ItemListDrop {
    enum Outcome {
        /// Nothing there takes rows: the list goes on to its own drop.
        case ignored
        /// Taken. The rows stay selected if they are still to be seen
        /// where they were dropped (the list shown).
        case taken(keepsSelection: Bool)
    }

    /// The drag is at this point. True when something there would
    /// take the rows: the drag stack shrinks over it.
    let moved: (NSPoint, NSWindow?) -> Bool
    /// The rows, in the list's order, were let go at this point.
    let dropped: ([ItemListRow], NSPoint, NSWindow?) -> Outcome
    /// The drag is over, however it ended.
    let ended: () -> Void
}

struct ItemList: NSViewRepresentable {
    /// What is shown: a change of it is another list, not an edit of
    /// this one, so its rows do not slide and it starts at the top.
    let surface: Surface
    let rows: [ItemListRow]
    /// The item whose panel is open, if one is.
    let selected: String?
    /// Whether rows can be dragged to another place in the list and
    /// ⌘-moved (not in an Inbox or Done).
    let reorder: Bool
    /// The selection came down to one row (its panel opens), or to
    /// none or several (it shuts).
    let select: (ItemListRow?) -> Void
    /// A double-click on a row: its title is edited in the panel
    /// (`MainWindowModel.editTitle`), not in the row.
    var editTitle: (ItemListRow) -> Void = { _ in }
    /// The rows selected, in the list's order, on each change of them:
    /// the panel says how many when there are several, and Copy takes
    /// them.
    var selectedCount: ([ItemListRow]) -> Void = { _ in }
    /// A row's checkbox, with the new "done".
    let toggle: (ItemListRow, Bool) -> Void
    /// `ids`, in order, now sit directly above `before` (nil: last).
    let move: ([String], String?) -> Void
    /// The right-click menu for the selected rows; nil is a separator.
    let menu: ([ItemListRow]) -> [AgendaTable.RowAction?]
    /// The list takes new items in a draft row (`DraftSlot`); nil is a
    /// list with none. It is this surface's own: text still in the row
    /// when another list is shown goes to the list it was typed under.
    var draft: DraftCapture?
    /// The list is a queue (an Inbox): a draft opens at its end, where
    /// every new item lands.
    var queue = false
    /// The list is a log (Done): what is typed in its draft is an item
    /// already done. The draft is on demand only (N or the toolbar's
    /// "+": no resting row, none by ↓ past the end) and always over the
    /// first row, where the newest lands; its box is the tick the item
    /// will carry, muted; a title sent does not wait in the slot (its
    /// row lands under the draft, not over it).
    var logs = false
    /// The toolbar's "+" (`MainWindowModel.newItemAtTop`): each change
    /// opens a draft over the first row (a queue's at its end).
    var openTop = 0
    /// A search hit was opened (`MainWindowModel.reveals`): each change
    /// brings the selected row into view, already selected or not.
    var reveals = 0
    /// Where rows dragged out of the list can go; nil is nowhere, and
    /// then a list that does not reorder does not drag either.
    var drop: ItemListDrop?
    /// A row closed while shown here stays where it was, ticked, for a
    /// beat before it leaves (`Linger`): a list's rows, Starred's and
    /// Assigned's, which drop a row once it is done.
    var lingers = false
    /// The items this window closed or reopened lately, newest last,
    /// from whichever control: the checkbox, the panel's tick, the
    /// state menu. Those new since the last update start or join the
    /// linger.
    var closes: [ItemListClose] = []
    /// An untick of a lingering row, with the row now below it that
    /// is not lingering (nil: none), in place of `toggle`: Starred's,
    /// whose entry went when the row was ticked and comes back there.
    var reopenLingering: ((ItemListRow, _ before: String?) -> Void)?

    /// The three panes start on one line: the first nav row, the first
    /// list row and the panel's status row are all centred 24 pt under
    /// the bar. The sidebar sets the line (the system's 10 pt over a
    /// 28 pt row, measured 2026-12-17); a 32 pt row here needs 8 pt
    /// over it to meet it; the panel's side is `ItemPanel.topPad`.
    static let topPad: CGFloat = 8

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> DndListView {
        var config = DndConfig()
        // The web's `ROW_HEIGHT`.
        config.itemHeight = 32
        // Room to scroll the last row (or the new-item row) off the edge.
        config.bottomPadding = 8
        // A click on no row shuts the panel, as it did in the list.
        config.clearOnBlankClick = true
        let list = DndListView(config: config)
        // Scrolls with the rows; the bar's edge stays where it is.
        list.topPadding = Self.topPad
        list.dataSource = context.coordinator
        list.delegate = context.coordinator
        // Plain N: a new item below the selection (`openDraft`).
        list.unhandledKey = { [weak coordinator = context.coordinator, weak list] event in
            guard let coordinator, let list,
                  event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                  event.charactersIgnoringModifiers == "n" else { return false }
            return coordinator.openDraft(list)
        }
        // The Calendar's selection (`AgendaTable.RowView`).
        list.selectionInset = 10
        list.selectionRadius = 6
        list.applyTokens(ground: .surface1)
        return list
    }

    func updateNSView(_ list: DndListView, context: Context) {
        DndTiming.measure("ItemList.apply") { context.coordinator.apply(self, to: list) }
    }

    final class Coordinator: NSObject, DndListDataSource, DndListDelegate {
        var parent: ItemList
        private var rows: [String: ItemListRow] = [:]
        /// What the list shows: `parent.rows` with the lingering rows
        /// put back where they were.
        private var shown: [ItemListRow] = []
        private var linger = Linger()
        private var flush: DispatchWorkItem?
        /// The newest of `closes` already taken.
        private var seenClose = 0
        private var surface: Surface?
        /// The model's selection as last carried into the list.
        private var synced: String?
        /// Inside `apply`: the list's own notices are not the user's.
        private var applying = false
        /// The keys last given to `selectedCount`.
        private var counted: [String] = []
        private weak var list: DndListView?
        private var slot: DraftSlot?
        /// The last `openTop` seen; nil before the first update.
        private var seenOpenTop: Int?
        /// The last `reveals` seen; nil before the first update.
        private var seenReveals: Int?
        /// Whether the slot has its resting row; nil before the first
        /// update.
        private var rests: Bool?

        init(_ parent: ItemList) {
            self.parent = parent
            super.init()
        }

        /// The list's draft, made with the list.
        private func attach(_ list: DndListView) -> DraftSlot {
            if let slot { return slot }
            let slot = DraftSlot(
                list: list, heldHeight: list.model.config.itemHeight,
                makeEditor: { [weak self] in DraftRow(done: self?.parent.logs ?? false) },
                makeHeld: { [weak list] text, selected in
                    let content = ItemRowContent()
                    content.show(
                        ItemListRow(id: "", workspace: nil, text: text, state: .backlog), selected: selected,
                        toggle: { _ in })
                    guard let list else { return content }
                    return DraftHeld(content: content, selected: selected, list: list)
                })
            // Quietly: the capture takes the panel from the selected
            // item, and goes back to it if dropped.
            slot.opening = { [weak self, weak list] in
                guard let self, let list, !list.selectedKeys.isEmpty else { return }
                self.applying = true
                list.model.selection.clear()
                list.render()
                self.applying = false
                self.count(list)
            }
            slot.selectRow = { [weak self, weak list] key in
                guard let self, let list else { return }
                list.model.selection.setSelectedKeys([key])
                list.render()
                list.scrollToKey(key)
                self.dndListSelectionDidChange(list)
            }
            slot.capture = parent.draft
            self.slot = slot
            return slot
        }

        /// At rest, the row at the end to type a new item into; a log
        /// has none, and holds no title sent.
        private func rest(_ slot: DraftSlot, in list: DndListView, logs: Bool) {
            guard rests != !logs else { return }
            rests = !logs
            slot.holds = !logs
            slot.leads = logs
            slot.rest = logs
                ? nil
                : (DraftRest { [weak slot] in slot?.open(above: nil, before: nil) }, list.model.config.itemHeight)
        }

        /// N: a draft below the topmost selected row (over the first
        /// with none; an Inbox's at its end). False where the list takes
        /// no new items.
        func openDraft(_ list: DndListView) -> Bool {
            guard parent.draft != nil else { return false }
            let order = list.order
            let above: String?
            if parent.logs {
                return attach(list).open(above: order.first, before: nil)
            } else if parent.queue {
                above = nil
            } else if let top = list.model.selection.top, let at = order.firstIndex(of: top) {
                above = at + 1 < order.count ? order[at + 1] : nil
            } else {
                above = order.first
            }
            return attach(list).open(above: above, before: above)
        }

        /// The toolbar's "+": a draft over the first row (an Inbox's at
        /// its end, where its items land), nothing selected.
        func openDraftAtTop(_ list: DndListView) {
            guard parent.draft != nil else { return }
            let above = parent.queue ? nil : list.order.first
            attach(list).open(above: above, before: parent.logs ? nil : above)
        }

        func apply(_ next: ItemList, to list: DndListView) {
            applying = true
            defer {
                applying = false
                // Rows that left, or another list: the selection may
                // have changed with no notice. Told after this view
                // update, not inside it.
                if list.selectedKeys != counted {
                    DispatchQueue.main.async { [weak self, weak list] in
                        guard let self, let list else { return }
                        self.count(list)
                    }
                }
            }
            self.list = list
            let slot = attach(list)
            rest(slot, in: list, logs: next.logs)
            let moved = surface != next.surface
            // Text typed under the last list is that list's item.
            if moved || next.draft == nil { slot.flush() }
            slot.capture = next.draft
            // Ticked rows linger on the list they were ticked on only.
            if moved || !next.lingers { endLinger() }
            let fresh = next.closes.filter { $0.serial > seenClose }
            seenClose = next.closes.last?.serial ?? seenClose
            if !moved, next.lingers { take(fresh) }
            let display = linger.overlay(next.rows)
            let grew = !moved && display.count > shown.count
            // The same rows as last time (the update was for something
            // else: the selection, say): the lookup, the order and
            // the rows on screen stand. A long list's are thousands.
            let unchanged = !moved && display == shown
            parent = next
            if !unchanged {
                shown = display
                rows = Dictionary(display.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            }
            list.model.config.reorder = next.reorder
            // An Inbox's rows have nowhere to go in it, and still drag
            // out to the sidebar.
            list.model.config.drag = next.reorder || next.drop != nil

            surface = next.surface
            // An item a draft sent takes its place in the draft's slot:
            // nothing slides, or it would cross the new row.
            let ids = display.map(\.id)
            let landed = !unchanged && !moved && slot.take(ids)
            if !unchanged { list.setOrder(ids, animated: !moved && !landed) }
            if !unchanged { list.reloadRows() }
            if moved { list.scrollToTop() }
            // Typing one item after another: the draft stays in view as
            // the list grows above it.
            if grew, slot.isOpen { list.scrollToTrailer() }
            // The toolbar's "+", pressed on this list: after this view
            // update, whose selection sync would otherwise follow it.
            if let seen = seenOpenTop, next.openTop != seen, !moved {
                DispatchQueue.main.async { [weak self, weak list] in
                    guard let self, let list else { return }
                    self.openDraftAtTop(list)
                }
            }
            seenOpenTop = next.openTop
            if let seen = seenReveals, next.reveals != seen, !moved, let id = next.selected, id == synced {
                list.scrollToKey(id)
            }
            seenReveals = next.reveals

            // The model's selection moves the list's only when it has
            // itself changed (a search hit opened, the panel shut):
            // several rows selected is the list's own state, with no
            // panel, and is left alone.
            guard next.selected != synced || moved else { return }
            // An item not in the rows yet (one just made, its create
            // back before the rows that hold it) is looked for again
            // with the next rows.
            if let id = next.selected, rows[id] == nil, !moved {
                if !list.selectedKeys.isEmpty {
                    list.model.selection.clear()
                    list.render()
                }
                return
            }
            synced = next.selected
            if let id = next.selected {
                if list.selectedKeys != [id] {
                    list.model.selection.setSelectedKeys([id])
                    list.render()
                    // Another list opens on the row; this one goes to it.
                    list.scrollToKey(id, animated: !moved)
                }
            } else if list.selectedKeys.count == 1 || moved {
                list.model.selection.clear()
                list.render()
            }
        }

        // MARK: DndListDataSource

        func dndListMakeRowContent(_ list: DndListView) -> NSView { ItemRowContent() }

        func dndList(_ list: DndListView, configure content: NSView, key: String, state: DndRowState) {
            guard let content = content as? ItemRowContent, let row = rows[key] else { return }
            content.show(row, selected: state.selected) { [weak self] done in
                guard let self, let row = self.rows[key] else { return }
                if !done, let reopen = self.parent.reopenLingering, self.linger.has(row.id) {
                    reopen(row, self.linger.below(row.id, in: self.shown))
                } else {
                    self.parent.toggle(row, done)
                }
            }
        }

        // MARK: Linger

        /// A close of a row on screen holds it in place, ticked, and
        /// pushes the whole group's exit to a beat after this close;
        /// a reopen of a lingering row leaves it where it is, open.
        /// Taken from the rows as they were before this update, which
        /// may already lack the row if the write's read came first.
        private func take(_ closes: [ItemListClose]) {
            var closed = false
            for close in closes {
                if close.closed {
                    guard let row = shown.first(where: { $0.id == close.id }) else { continue }
                    linger.close(row, in: shown)
                    closed = true
                } else {
                    linger.reopen(close.id)
                }
            }
            if closed { armFlush() }
        }

        private func armFlush() {
            flush?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.endLinger()
                self.refresh()
            }
            flush = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Linger.beat, execute: work)
        }

        private func endLinger() {
            flush?.cancel()
            flush = nil
            linger = Linger()
        }

        /// The same rows again, with the linger as it now is.
        private func refresh() {
            guard let list else { return }
            apply(parent, to: list)
        }

        // MARK: DndListDelegate

        func dndListSelectionDidChange(_ list: DndListView) {
            guard !applying else { return }
            let keys = list.selectedKeys
            let one = keys.count == 1 ? rows[keys[0]] : nil
            synced = one?.id
            parent.select(one)
            count(list)
        }

        private func count(_ list: DndListView) {
            let keys = list.selectedKeys
            guard keys != counted else { return }
            counted = keys
            let picked = Set(keys)
            parent.selectedCount(shown.filter { picked.contains($0.id) })
        }

        func dndList(_ list: DndListView, didMove keys: [String], before: String?) {
            parent.move(keys, before)
        }

        func dndList(_ list: DndListView, didDoubleClick key: String) {
            guard let row = rows[key] else { return }
            parent.editTitle(row)
        }

        func dndList(_ list: DndListView, dragDidMoveTo windowPoint: NSPoint, keys: [String]) {
            list.dragStackShrunk = parent.drop?.moved(windowPoint, list.window) ?? false
        }

        func dndList(_ list: DndListView, dragWillEndAt windowPoint: NSPoint, keys: [String]) -> Bool {
            guard let drop = parent.drop else { return false }
            // In the order shown, whatever order they were picked in.
            let dragged = Set(keys)
            let rows = shown.filter { dragged.contains($0.id) }
            switch drop.dropped(rows, windowPoint, list.window) {
            case .ignored:
                return false
            case .taken(let keepsSelection):
                // Rows that went elsewhere, or were starred or binned,
                // are done with, as on the web.
                if !keepsSelection {
                    list.model.selection.clear()
                    list.render()
                }
                return true
            }
        }

        func dndListDragDidEnd(_ list: DndListView) {
            parent.drop?.ended()
        }

        /// ↓ on the last row (or in an empty list): a draft at the end.
        func dndListNavigatePastEnd(_ list: DndListView) -> Bool {
            guard parent.draft != nil, !parent.logs else { return false }
            return attach(list).open(above: nil, before: nil)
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

/// The web's done linger (`lingerChain` in `js/web/src/Workspace.tsx`):
/// a row ticked off a list that drops done rows stays where it was,
/// ticked, for `beat` before it goes. Each tick inside the beat of the
/// one before joins the group and holds it all another beat from
/// itself, so a run of ticks leaves together once the user stops,
/// rather than the rows under the pointer sliding up between clicks.
/// Purely a display tail: the item is Done the moment it is ticked.
/// Only ticks made in this list linger; a row closed elsewhere (another
/// window, another device) leaves at the next read, as it did before.
struct Linger {
    /// The web's `DONE_LINGER_MS`.
    static let beat: TimeInterval = 2

    private struct Entry {
        var row: ItemListRow
        /// Where the row was among the rows that do not linger, when
        /// it was ticked: each one after the rows ticked before it had
        /// gone, as the web's capture.
        let index: Int
        /// Unticked while lingering: the row stays, open, until a read
        /// has it back in its own place.
        var reopened = false
    }

    private var entries: [Entry] = []

    /// `row` was ticked in `shown`, the rows on screen.
    mutating func close(_ row: ItemListRow, in shown: [ItemListRow]) {
        entries.removeAll { $0.row.id == row.id }
        let lingering = Set(entries.map(\.row.id))
        let rest = shown.filter { !lingering.contains($0.id) }
        let index = rest.firstIndex { $0.id == row.id } ?? rest.count
        var ticked = row
        ticked.state = .done
        // Muted at once: the row is done with, and only stays so the
        // rows under the pointer do not slide up.
        ticked.muted = true
        entries.append(Entry(row: ticked, index: index))
    }

    /// `id` is lingering, ticked or reopened.
    func has(_ id: String) -> Bool { entries.contains { $0.row.id == id } }

    /// The first row under `id` in `shown` that is not lingering.
    func below(_ id: String, in shown: [ItemListRow]) -> String? {
        guard let at = shown.firstIndex(where: { $0.id == id }) else { return nil }
        return shown[(at + 1)...].first { !has($0.id) }?.id
    }

    mutating func reopen(_ id: String) {
        guard let i = entries.firstIndex(where: { $0.row.id == id }) else { return }
        entries[i].reopened = true
        entries[i].row.state = .todo
        entries[i].row.muted = false
    }

    /// `rows` as read, with the lingering ones where they were. A row
    /// still in the read (its write not yet read back) is shown ticked
    /// in its own place; one gone from it is put back at its index,
    /// replayed newest first (`restoreCapturedPositions` in
    /// `js/web/src/linger.ts`). A reopened row the read has back again
    /// is the read's.
    mutating func overlay(_ rows: [ItemListRow]) -> [ItemListRow] {
        guard !entries.isEmpty else { return rows }
        let present = Set(rows.map(\.id))
        entries.removeAll { $0.reopened && present.contains($0.row.id) }
        let lingering = Set(entries.map(\.row.id))
        var out = rows.filter { !lingering.contains($0.id) }
        for entry in entries.reversed() {
            out.insert(entry.row, at: min(max(entry.index, 0), out.count))
        }
        return out
    }
}

final class ClosureMenuItem: NSMenuItem {
    private let run: () -> Void

    init(_ action: AgendaTable.RowAction) {
        run = action.run
        super.init(title: action.title, action: #selector(fire(_:)), keyEquivalent: action.key)
        keyEquivalentModifierMask = []
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("not built from a nib") }

    @objc private func fire(_ sender: Any?) { run() }
}

/// An open row's or card's planned date after its title, as the web's
/// (`WhenBadge` in `js/web`): the short label alone (`WhenBadge` in the
/// Kit), medium weight, on a small rounded pill shaded with a tint of
/// its own ink, so it reads on a plain row and on a selected one alike
/// (where the inks are the selection's). Today's is in `warning`.
/// Drawn, not a field: one more label per row costs a recycled list
/// more than a draw.
final class WhenPill: NSView {
    private static let font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
    private static let padX: CGFloat = 5
    private static let padY: CGFloat = 1
    private static let radius: CGFloat = 5

    private var label: WhenBadge.Label?

    /// Show the label for `when` (nil: nothing). Hidden with none.
    func show(_ when: String?) {
        let next = when.flatMap {
            WhenBadge.label(
                $0, now: Date(),
                labels: (today: String(localized: "Today"), tomorrow: String(localized: "Tomorrow")))
        }
        isHidden = next == nil
        guard next != label else { return }
        label = next
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        guard let label else { return .zero }
        let size = (label.text as NSString).size(withAttributes: [.font: Self.font])
        return NSSize(width: ceil(size.width) + Self.padX * 2, height: ceil(size.height) + Self.padY * 2)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let label else { return }
        let ink: NSColor = label.today ? .warning : .textSecondary
        ink.withAlphaComponent(0.12).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: Self.radius, yRadius: Self.radius).fill()
        let text = NSAttributedString(string: label.text, attributes: [.font: Self.font, .foregroundColor: ink])
        let size = text.size()
        text.draw(at: NSPoint(x: Self.padX, y: (bounds.height - size.height) / 2))
    }
}

/// A row's checkbox: the box `ItemCheckbox` draws, as a plain view that
/// takes its own clicks. Not a hosted SwiftUI button, which costs a
/// couple of milliseconds a row each time the list recycles one.
/// Held down, the box shrinks a touch and eases back on release, and a
/// tick plays the check, as the web's do (`CheckMotion`).
final class RowCheck: NSView, DndInteractiveView {
    var state: ItemState = .todo {
        didSet {
            guard state != oldValue else { return }
            // The user's own click, read back: animate. Anything else (a
            // recycled row, a sync, an Undo) just shows the state.
            let own = armed.map { CACurrentMediaTime() - $0 < Self.armedFor } ?? false
            armed = nil
            box.show(state, animated: own)
        }
    }
    /// The row is selected: the outline steps away from the selection's
    /// fill (`selection_control`).
    var onSelection = false {
        didSet { if onSelection != oldValue { box.onSelection = onSelection } }
    }
    var toggle: (Bool) -> Void = { _ in }
    private let box = RowCheckBox()
    private var pressed = false {
        didSet { if pressed != oldValue { press(pressed) } }
    }
    /// When this box was last clicked: the state the click asked for
    /// comes back through the model a moment later, and is animated if it
    /// lands within `armedFor`.
    private var armed: CFTimeInterval?
    private static let armedFor: CFTimeInterval = 0.6

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        box.wantsLayer = true
        addSubview(box)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not built from a nib") }

    override func layout() {
        super.layout()
        box.frame = bounds
    }

    /// The box is drawing only: every click is the control's.
    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? self : nil
    }

    /// Held: to `CheckMotion.pressScale` quickly; let go: back, easing.
    private func press(_ on: Bool) {
        guard let layer = box.layer else { return }
        let target = on ? Self.scaled(layer.bounds, CheckMotion.pressScale) : CATransform3DIdentity
        let from = layer.presentation()?.transform ?? layer.transform
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = target
        CATransaction.commit()
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            layer.removeAnimation(forKey: "press")
            layer.transform = CATransform3DIdentity
            return
        }
        let animation = CABasicAnimation(keyPath: "transform")
        animation.fromValue = NSValue(caTransform3D: from)
        animation.toValue = NSValue(caTransform3D: target)
        animation.duration = on ? CheckMotion.press : CheckMotion.release
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(animation, forKey: "press")
    }

    /// `scale` about the middle: AppKit pins a view's layer at its
    /// corner, so the scale is wrapped in a move to the centre and back.
    private static func scaled(_ bounds: CGRect, _ scale: CGFloat) -> CATransform3D {
        var t = CATransform3DMakeTranslation(bounds.midX, bounds.midY, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        return CATransform3DTranslate(t, -bounds.midX, -bounds.midY, 0)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Under the pointer the box's border darkens, as the web's
    /// (`input.task-check:hover`).
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(
            NSTrackingArea(
                rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self))
    }

    override func mouseEntered(with event: NSEvent) { box.hovered = true }
    override func mouseExited(with event: NSEvent) { box.hovered = false }

    override func mouseDown(with event: NSEvent) { pressed = true }

    override func mouseDragged(with event: NSEvent) {
        pressed = bounds.contains(convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        guard pressed else { return }
        pressed = false
        armed = CACurrentMediaTime()
        toggle(!state.isClosed)
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? {
        state == .cancelled
            ? String(localized: "Reopen")
            : state.isClosed ? String(localized: "Mark as not done") : String(localized: "Mark as done")
    }
    override func accessibilityPerformPress() -> Bool {
        toggle(!state.isClosed)
        return true
    }
}

/// The drawing half of `RowCheck` (and of a draft row's open box), on its
/// own layer so the press can scale it without the control's frame
/// moving. The box `ItemCheckArt.drawRowBox` draws, as the web's layers
/// (`TaskCheck.tsx`): the fill, the ring over it, the mark (tick or
/// cross) over both, each a shape layer so the check can move them
/// apart (`CheckMotion`). Their colours are resolved for the view's
/// appearance, the on-selection one on a lit row included.
final class RowCheckBox: NSView, TintedView {
    private(set) var state: ItemState = .todo
    /// The fill in the muted ink: a log's draft row, whose tick says
    /// what the item will be and is no control.
    var muted = false {
        didSet { if muted != oldValue { recolour() } }
    }
    var hovered = false {
        didSet { if hovered != oldValue { recolour() } }
    }
    var onSelection = false {
        didSet { if onSelection != oldValue { recolour() } }
    }

    private let fill = CAShapeLayer()
    private let ring = CAShapeLayer()
    /// The tick and the cross, scaled together with the fill.
    private let mark = CALayer()
    private let tick = CAShapeLayer()
    private let cross = CAShapeLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        ring.fillColor = nil
        ring.lineWidth = CheckMetrics.border
        for glyph in [tick, cross] {
            glyph.fillColor = nil
            glyph.lineCap = .round
            glyph.lineJoin = .round
            mark.addSublayer(glyph)
        }
        show(.todo, animated: false)
        recolour()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not built from a nib") }

    override var wantsUpdateLayer: Bool { true }

    override func makeBackingLayer() -> CALayer {
        let layer = CALayer()
        for sub in [fill, ring, mark] as [CALayer] { layer.addSublayer(sub) }
        return layer
    }

    /// The colours, for the appearance the box is drawn in now. Set
    /// outright, not only from `updateLayer`, which AppKit calls only on
    /// a redraw: a shape layer left uncoloured fills black and strokes
    /// nothing. Again whenever the appearance (a lit row's, the
    /// window's, light or dark), the pointer or the selection changes,
    /// and on a redraw (the theme).
    private func recolour() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            fill.fillColor = (muted ? NSColor.textMuted : NSColor.accent).cgColor
            ring.strokeColor =
                (onSelection ? NSColor.selectionControl : PaneColor.checkbox(.load(), hovered: hovered)).cgColor
            tick.strokeColor = NSColor.surface1.cgColor
            cross.strokeColor = NSColor.textMuted.cgColor
        }
        CATransaction.commit()
    }

    override func updateLayer() { recolour() }

    func tintChanged() { recolour() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        recolour()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        recolour()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        for sub in [fill, ring, mark, tick, cross] as [CALayer] { sub.contentsScale = scale }
    }

    /// The layers' shapes, the box `CheckMetrics.side` across in the
    /// middle of the view. y up, as AppKit lays a layer out.
    override func layout() {
        super.layout()
        let side = CheckMetrics.side
        let box = CGRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
        let local = CGRect(origin: .zero, size: box.size)
        let radius = side * CheckMetrics.radius
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Bounds and position, not frame: a layer's frame is undefined
        // while it has a transform (the open fill's shrink).
        for sub in [fill, ring, mark] as [CALayer] {
            sub.bounds = local
            sub.position = CGPoint(x: box.midX, y: box.midY)
        }
        for sub in [tick, cross] as [CALayer] {
            sub.bounds = local
            sub.position = CGPoint(x: local.midX, y: local.midY)
        }
        fill.path = Squircle.path(in: local, radius: radius)
        let half = CheckMetrics.border / 2
        ring.path = Squircle.path(in: local.insetBy(dx: half, dy: half), radius: radius - half)
        tick.path = Self.glyph(cancelled: false, side: side)
        cross.path = Self.glyph(cancelled: true, side: side)
        tick.lineWidth = side / 8
        cross.lineWidth = side / 8
        CATransaction.commit()
    }

    /// `CheckGlyph`'s strokes in a box `side` across, flipped to y up.
    private static func glyph(cancelled: Bool, side: CGFloat) -> CGPath {
        let unit = side / 16
        let path = CGMutablePath()
        for stroke in CheckGlyph.strokes(cancelled: cancelled) {
            for (i, point) in stroke.enumerated() {
                let p = CGPoint(x: point.x * unit, y: side - point.y * unit)
                if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
            }
        }
        return path
    }

    /// Show `state`: on the user's own tick with the check, on their own
    /// untick easing back to the open box, otherwise at once.
    func show(_ state: ItemState, animated: Bool) {
        let was = self.state
        self.state = state
        let done = state == .done
        let motion = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        CATransaction.begin()
        // Only an untick eases through the layers' own actions; the check
        // is the explicit animation below, over the end state set here.
        let untick = motion && was == .done && !done
        CATransaction.setDisableActions(!untick)
        CATransaction.setAnimationDuration(CheckMotion.untick)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        ring.opacity = done ? 0 : 1
        ring.transform = CATransform3DIdentity
        fill.opacity = done ? 1 : 0
        fill.transform = done ? CATransform3DIdentity : Self.scale(CheckMotion.fillOpen)
        mark.opacity = done || state == .cancelled ? 1 : 0
        mark.transform = CATransform3DIdentity
        tick.isHidden = state == .cancelled
        cross.isHidden = state != .cancelled
        tick.strokeEnd = 1
        CATransaction.commit()
        if motion && done && was != .done { playCheck() }
    }

    private func playCheck() {
        let ringOut = CAAnimationGroup()
        ringOut.animations = [
            Self.basic("opacity", from: 1, to: 0),
            Self.basic("transform", from: Self.scale(1), to: Self.scale(CheckMotion.ringScale)),
        ]
        ringOut.duration = CheckMotion.ring
        ringOut.timingFunction = CAMediaTimingFunction(name: .linear)
        ring.add(ringOut, forKey: "check")

        let grow = CAKeyframeAnimation(keyPath: "transform")
        grow.values = [CheckMotion.fillFrom, CheckMotion.fillOver, 1].map { NSValue(caTransform3D: Self.scale($0)) }
        grow.keyTimes = [0, NSNumber(value: CheckMotion.growOut), 1]
        grow.timingFunctions = [
            CheckMotion.mediaCurve(CheckMotion.growOutCurve), CheckMotion.mediaCurve(CheckMotion.growBackCurve),
        ]
        grow.duration = CheckMotion.grow
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, 1, 1]
        fade.keyTimes = [0, NSNumber(value: CheckMotion.fadeIn), 1]
        fade.duration = CheckMotion.grow
        let fillIn = CAAnimationGroup()
        fillIn.animations = [grow, fade]
        fillIn.duration = CheckMotion.grow
        fill.add(fillIn, forKey: "check")
        mark.add(grow, forKey: "check")

        let draw = CABasicAnimation(keyPath: "strokeEnd")
        draw.fromValue = 0
        draw.toValue = 1
        draw.duration = CheckMotion.draw
        draw.beginTime = tick.convertTime(CACurrentMediaTime(), from: nil) + CheckMotion.drawDelay
        draw.fillMode = .backwards
        draw.timingFunction = CheckMotion.mediaCurve(CheckMotion.drawCurve)
        tick.add(draw, forKey: "check")
    }

    private static func basic(_ key: String, from: Any, to: Any) -> CABasicAnimation {
        let animation = CABasicAnimation(keyPath: key)
        animation.fromValue = from
        animation.toValue = to
        return animation
    }

    /// A layer's frame-sized shapes scale about their middle (the
    /// default anchor), so a plain scale does.
    private static func scale(_ s: CGFloat) -> CATransform3D {
        CATransform3DMakeScale(s, s, 1)
    }
}

/// A row's content: the checkbox, the text, then at the far edge the
/// star or the small print, over the hairline to the next row.
final class ItemRowContent: NSView {
    private static let edge: CGFloat = 20
    private static let checkSide: CGFloat = 22

    private let check = RowCheck()
    private let title = NSTextField(labelWithString: "")
    private let note = NSTextField(labelWithString: "")
    private let stamp = NSTextField(labelWithString: "")
    private let star = NSImageView(image: StarArt.row)
    private let when = WhenPill()
    private var selected = false

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        star.setAccessibilityLabel(String(localized: "Starred"))
        title.font = .systemFont(ofSize: NSFont.systemFontSize)
        title.lineBreakMode = .byTruncatingTail
        title.maximumNumberOfLines = 1
        note.font = .systemFont(ofSize: NSFont.systemFontSize)
        note.textColor = .textMuted
        note.lineBreakMode = .byTruncatingTail
        note.alignment = .right
        stamp.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        stamp.textColor = .textSecondary
        for view in [check, stamp, title, when, note, star] { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not built from a nib") }

    func show(_ row: ItemListRow, selected: Bool, toggle: @escaping (Bool) -> Void) {
        when.show(row.state.isClosed ? nil : row.when)
        check.state = row.state
        check.onSelection = selected
        check.toggle = toggle
        // An item with no title says so, in the secondary colour.
        title.stringValue = ItemTitle.shown(row.text)
        title.textColor = row.muted || row.text.isEmpty ? .textSecondary : NSColor.textPrimary
        note.stringValue = row.note ?? ""
        note.isHidden = (row.note ?? "").isEmpty
        stamp.stringValue = row.stamp ?? ""
        stamp.isHidden = (row.stamp ?? "").isEmpty
        star.isHidden = !row.starred
        if selected != self.selected {
            self.selected = selected
            needsDisplay = true
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let mid = bounds.midY
        let side = Self.checkSide
        // The 14 pt box at the edge, on whole points; the text column
        // stays where a 15 pt slot put it.
        check.frame = NSRect(x: Self.edge - (side - 14) / 2, y: mid - side / 2, width: side, height: side)
        var right = bounds.maxX - Self.edge
        // With small print at the edge, the star follows the text.
        let trailingStar = !star.isHidden && !note.isHidden
        if !star.isHidden, !trailingStar {
            star.frame = NSRect(x: right - 13, y: mid - 6.5, width: 13, height: 13)
            right = star.frame.minX - 8
        }
        var left = Self.edge + 15 + 5
        // The cell's size, not the intrinsic one: that leaves out
        // the cell's 2 pt of padding either side, and a frame that
        // narrow truncates every label. A frame overhangs its edge
        // by the padding so the glyphs still meet it.
        let pad: CGFloat = 2
        if !stamp.isHidden {
            // As wide as it reads: the text follows at the box's gap,
            // glyph to glyph (the box ends 1 pt short of its 15 pt
            // slot, the stamp's glyphs `pad` short of its frame).
            let width = ceil(stamp.cell?.cellSize.width ?? stamp.intrinsicContentSize.width)
            let height = ceil(stamp.intrinsicContentSize.height)
            stamp.frame = NSRect(x: left - pad, y: mid - height / 2, width: width, height: height)
            left = stamp.frame.maxX - pad + 1 + 5
        }
        if !note.isHidden {
            // The text keeps at least half the row.
            let wanted = ceil(note.cell?.cellSize.width ?? note.intrinsicContentSize.width)
            let width = min(wanted, max(0, (right - left) / 2))
            let height = ceil(note.intrinsicContentSize.height)
            note.frame = NSRect(x: right + pad - width, y: mid - height / 2, width: width, height: height)
            right = note.frame.minX - 8
        }
        let height = ceil(title.intrinsicContentSize.height)
        var width = max(0, right - left)
        // What follows the title, close after it: the date, then the
        // star when the small print has the edge. The title gives way
        // to them.
        let pill = when.isHidden ? .zero : when.intrinsicContentSize
        var after: CGFloat = 0
        if !when.isHidden { after += pill.width + 6 }
        if trailingStar { after += 13 + 6 }
        if after > 0 {
            width = min(max(0, width - after), ceil(title.cell?.cellSize.width ?? width))
        }
        title.frame = NSRect(x: left, y: mid - height / 2, width: width, height: height)
        var next = left + width - pad + 6
        if !when.isHidden {
            when.frame = NSRect(x: next, y: (mid - pill.height / 2).rounded(), width: pill.width, height: pill.height)
            next = when.frame.maxX + 6
        }
        if trailingStar {
            star.frame = NSRect(x: next, y: mid - 6.5, width: 13, height: 13)
        }
    }

    /// The hairline under the row. A selected row has none: the
    /// selection's ground is the edge, and a line across a run of
    /// selected rows flickers as they slide.
    /// Off on trial since 2026-12-19: the rows with nothing between them.
    private static let lined = false

    override func draw(_ dirtyRect: NSRect) {
        guard Self.lined, !selected else { return }
        PaneColor.rule(.load()).setFill()
        NSRect(x: Self.edge, y: bounds.maxY - 1, width: max(0, bounds.width - Self.edge * 2), height: 1).fill()
    }
}

/// A Calendar day's new row: an event's pill where a row has its
/// checkbox (what is added there is an event), and a field to type the next item into (the web's
/// `.row-new`). The row has no fill of its own, with the keyboard or
/// without: the caret is the mark.
/// Return adds the item and keeps the keyboard for the one after;
/// Return on nothing and Escape give the keyboard back (an Escape with
/// a title adding it), and ↑ in the empty field goes to the last row.
/// Text left in it when the keyboard goes elsewhere is added too.
///
/// Return leaves the text in the field until the item is a row
/// (`settle`): the write is off the main thread, and a field emptied at
/// once shows its placeholder for a frame or two before the row draws
/// in its place. Held, the text stands still and the row appears under
/// it as the field empties and steps down.
///
/// The row a Calendar day's "+" opens at the end of that day
/// (`AgendaTable`), where `edge` is the cell's own margin. A list's
/// draft is `DraftRow`.
final class ItemAddRow: NSView, NSTextFieldDelegate {
    /// From the row's left edge to its pill, and from its text's end to
    /// the right edge.
    private let edge: CGFloat

    /// The field took the keyboard.
    var began: () -> Void = {}
    /// Its text as typed, less what Return has already sent.
    var typed: (String) -> Void = { _ in }
    /// The text is an item: by Return (true), or by the keyboard
    /// leaving, with the press that took it and whether by Escape.
    var commit: (String, Bool, NSPoint?, Bool) -> Void = { _, _, _, _ in }
    /// Left with nothing typed: by Escape (true), and the press that
    /// took the keyboard.
    var ended: (Bool, NSPoint?) -> Void = { _, _ in }
    /// The keyboard goes back to the list, onto its last row if so.
    var leave: (Bool) -> Void = { _ in }

    /// An event row's pill, as drawing only: a click on it is the field's.
    private final class Pill: NSHostingView<EventPill> {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    private let pill = Pill(rootView: EventPill())
    private let field = FocusField()
    /// Sent by Return and not yet a row; still in the field.
    private var pending: String?
    /// Escape is why the keyboard is leaving, with nothing typed.
    private var cancelling = false
    /// Escape is why the keyboard is leaving, with a title to add.
    private var escaping = false

    override var isFlipped: Bool { true }

    init(edge: CGFloat = 20) {
        self.edge = edge
        super.init(frame: .zero)
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        // A row's ink, so a row held selected reads as one.
        field.textColor = .textPrimary
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.lineBreakMode = .byTruncatingTail
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        // In the pill's ink, not the system's placeholder colour.
        field.placeholderAttributedString = NSAttributedString(
            string: String(localized: "Add an item…"),
            attributes: [.foregroundColor: NSColor.textMuted, .font: field.font as Any])
        field.delegate = self
        field.focused = { [weak self] in self?.began() }
        pill.sizingOptions = []
        addSubview(pill)
        addSubview(field)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not built from a nib") }

    var isEditing: Bool { field.currentEditor() != nil }

    func focus() {
        window?.makeFirstResponder(field)
    }

    /// The field's text less what Return has sent, trimmed.
    private var typedText: String {
        var text = Substring(field.stringValue)
        if let pending {
            let rest = text.drop { $0.isWhitespace || $0.isNewline }
            text = rest.hasPrefix(pending) ? rest.dropFirst(pending.count) : ""
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Return: send what has been typed and hold it in the field until
    /// it lands. False when there is nothing to send.
    private func submit() -> Bool {
        // One on its way: Return again is not a second item.
        guard pending == nil else { return true }
        let text = typedText
        guard !text.isEmpty else { return false }
        pending = text
        commit(text, true, nil, false)
        // A write that failed lands nothing: the text stays, to send again.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            if self?.pending == text { self?.pending = nil }
        }
        return true
    }

    /// The item Return sent is in the rows: the field lets go of it,
    /// and keeps anything typed after it.
    func settle() {
        guard pending != nil else { return }
        let rest = typedText
        pending = nil
        field.stringValue = rest
    }

    /// The row is done with: add what has been typed and not yet sent,
    /// if anything, and empty the field. `click` is the press that took
    /// the keyboard away.
    func flush(click: NSPoint? = nil) {
        let text = typedText
        let cancelled = cancelling
        let escaped = escaping
        cancelling = false
        escaping = false
        pending = nil
        field.stringValue = ""
        if text.isEmpty {
            ended(cancelled, click)
        } else {
            commit(text, false, click, escaped)
        }
    }

    override func layout() {
        super.layout()
        let mid = bounds.midY
        // The checkbox's column and the text column. The pill is as
        // tall as the line of text, as a one-line event's is, so it
        // stands still when the item takes the row's place.
        let left = edge + 15 + 5
        let height = ceil(field.intrinsicContentSize.height)
        pill.frame = NSRect(x: edge, y: mid - height / 2, width: 14, height: height)
        field.frame = NSRect(
            x: left, y: mid - height / 2, width: max(0, bounds.maxX - edge - left), height: height)
    }

    /// Anywhere on the row is the field.
    override func mouseDown(with event: NSEvent) {
        focus()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .iBeam)
    }

    // MARK: NSTextFieldDelegate

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            if !submit() { leave(false) }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            // Escape keeps what is typed: the keyboard leaving adds it
            // (`flush`), as the web's draft and the board's card do.
            // Only an empty row is a cancel.
            escaping = !typedText.isEmpty
            cancelling = !escaping
            leave(false)
            cancelling = false
            escaping = false
            return true
        case #selector(NSResponder.moveUp(_:)):
            guard field.stringValue.isEmpty else { return false }
            leave(true)
            return true
        default:
            return false
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        typed(typedText)
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        // A press that is taking the keyboard: where it landed says
        // whether the item being typed is wanted in the panel.
        var click: NSPoint?
        if let event = NSApp.currentEvent, event.type == .leftMouseDown || event.type == .leftMouseUp,
           event.window === window {
            click = event.locationInWindow
        }
        flush(click: click)
    }
}

/// A list's draft row (`DraftSlot`): a row's open box and a field to
/// type the new item's title into, on the list's own ground (the web's
/// draft row). `done`: a log's (Done), the box a muted tick.
final class DraftRow: NSView, NSTextFieldDelegate, DraftEditor, DraftTitled {
    private static let edge: CGFloat = 20
    var height: CGFloat { 32 }
    var resized: () -> Void = {}
    var typed: (String) -> Void = { _ in }
    var finished: (String, DraftEditorEnd) -> Void = { _, _ in }

    private let box = RowCheckBox()
    private let field = FocusField()

    override var isFlipped: Bool { true }

    init(done: Bool = false) {
        super.init(frame: .zero)
        if done {
            box.muted = true
            box.show(.done, animated: false)
        }
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.textColor = .textPrimary
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.lineBreakMode = .byTruncatingTail
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.placeholderAttributedString = NSAttributedString(
            string: String(localized: "Add an item…"),
            attributes: [.foregroundColor: NSColor.textMuted, .font: field.font as Any])
        field.delegate = self
        addSubview(box)
        addSubview(field)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not built from a nib") }

    var title: String { field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }

    func focus() {
        window?.makeFirstResponder(field)
    }

    func clear() {
        field.stringValue = ""
    }

    override func layout() {
        super.layout()
        let mid = bounds.midY
        let edge = Self.edge
        box.frame = NSRect(x: edge, y: mid - 7, width: 14, height: 14)
        let left = edge + 15 + 5
        let height = ceil(field.intrinsicContentSize.height)
        field.frame = NSRect(
            x: left, y: mid - height / 2, width: max(0, bounds.maxX - edge - left), height: height)
    }

    override func mouseDown(with event: NSEvent) {
        focus()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .iBeam)
    }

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
        typed(title)
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        finished(title, .left(DraftRow.press(in: window)))
    }

    /// The press that is taking the keyboard, if one is: where it
    /// landed says whether the item is wanted in the panel.
    static func press(in window: NSWindow?) -> NSPoint? {
        guard let event = NSApp.currentEvent, event.type == .leftMouseDown || event.type == .leftMouseUp,
              event.window === window else { return nil }
        return event.locationInWindow
    }
}

/// A list's draft slot at rest: the row after the last one, drawn as
/// an empty `DraftRow`, its placeholder saying where a new item goes. A
/// press opens a draft in its place.
final class DraftRest: NSView {
    private static let edge: CGFloat = 20
    private let box = RowCheckBox()
    private let label = NSTextField(labelWithString: String(localized: "Add an item…"))
    private let open: () -> Void

    override var isFlipped: Bool { true }

    init(open: @escaping () -> Void) {
        self.open = open
        super.init(frame: .zero)
        label.font = .systemFont(ofSize: NSFont.systemFontSize)
        label.textColor = .textMuted
        label.lineBreakMode = .byTruncatingTail
        addSubview(box)
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not built from a nib") }

    override func layout() {
        super.layout()
        let mid = bounds.midY
        let edge = Self.edge
        box.frame = NSRect(x: edge, y: mid - 7, width: 14, height: 14)
        let left = edge + 15 + 5
        let height = ceil(label.intrinsicContentSize.height)
        label.frame = NSRect(
            x: left, y: mid - height / 2, width: max(0, bounds.maxX - edge - left), height: height)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        open()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .iBeam)
    }
}

/// A text field that says when it takes the keyboard.
private final class FocusField: NSTextField {
    var focused: () -> Void = {}

    override func becomeFirstResponder() -> Bool {
        let took = super.becomeFirstResponder()
        // A table gives the editor of a field in one of its rows a
        // ground of its own (the Calendar's day row): the pane's is
        // the ground here.
        if took { (currentEditor() as? NSTextView)?.drawsBackground = false }
        if took { focused() }
        return took
    }
}
