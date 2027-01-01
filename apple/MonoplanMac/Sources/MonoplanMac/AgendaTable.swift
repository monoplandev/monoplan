// The Calendar's list, as an AppKit table (2026-11-17, after the iOS
// page's `AgendaCollection.swift`). The Calendar opens on Today with
// the days gone by above it, and a SwiftUI `List` cannot be opened
// part-way down reliably. Here every row has a fixed height, so the
// table knows exactly where Today's header is and the scroll view is
// put there, on each layout until the pane has settled, and again by
// the toolbar's "Today".
//
// What is overdue (the engine's Overdue group) has a section of its own right above Today, there only while
// something is overdue (`spec/calendar-plan.md` "Overdue"). When it is
// there it is what the table opens on and what "Today" comes back to,
// so what is owed is never left above the top of the pane.
//
// The days come shaped by the engine (`Engine.calendar`): every day
// from Today on has a header, empty or not, for two weeks ahead and
// through to the last day something is on, as the web's Upcoming does
// by default, unless "Hide Empty Days" under the toolbar's filter
// button is on; the days gone by unless "Hide Past Days" is; Overdue as
// its own group.
//
// The rows are the window's SwiftUI rows, hosted in the cells and
// rewritten in place; a day's header is a group row. A click selects an
// item, which opens its panel, as in the lists. A right-click anywhere
// on an item's row opens its menu: the menu is the table's, not the
// hosted content's, which would only take a click on what it draws.
//
// Several rows can be selected, of one day (`spec/calendar-plan.md`
// "Agenda", the web's rule): the lists' own selection (`DndSelection`)
// with that day's rows as its order, so ⇧ and ⌘ clicks, ⇧↑ / ⇧↓ and ⌘A
// stop at the day's edge, and a click or plain ↑ / ↓ on another day
// starts afresh there. The table's selection only draws it.
//
// The selected row has a soft ground, not
// the accent colour: the web's, a pale blue in the key window and a
// grey in any other (`NSColor.selection`, `RowView`).
//
// Drag to reschedule (`spec/calendar-plan.md` "Reschedule"; the web's
// `Upcoming.tsx`): a press on an item's row that travels 4 pt picks the
// row up, the day section under the pointer is tinted, the pane's top
// and bottom edges scroll it, and letting go writes the row's date onto
// that day (`AgendaDrop`). Escape cancels. As on the web the agenda is
// not the dnd list, and takes its parts: the stack that follows the
// pointer is `DndDragOverlay` and the edge scroll `DndAutoscroll`
// (`apple/MonoplanDnd`). Nothing of the table's own drag is used
// (`spec/mac-dnd-plan.md` "Phase 2 attempt"): no `NSDraggingSession`,
// no pasteboard, no drop feedback of AppKit's. A press on a selected row
// carries every selected row.
//
// A `when` covering several days has a row on each (`Engine.agenda`
// spreads it, each row with its `span`): "Day 2" under the title, the
// time lane what the day holds of it (`AgendaEntry.lane`), and only the
// first row shown picks up a drag, as the web's span tails. A repeating
// event has a row on every day it falls on, each with its occurrence's
// `when`; any of them drags, and takes the series with it.
//
// A day's Add (`spec/calendar-plan.md` "A day's Add"; the web's
// `.upcoming-day-add`): each day from Today on has a "+" right after
// its heading, shown while the pointer is on any line of the day,
// Today as any other. It opens a row to type into at the end of that
// day, in place of an empty day's "Nothing scheduled": the row after a
// list's last (`ItemAddRow`), with its keys. Return makes the item on
// that day and keeps the row for the next; Return on nothing, Escape
// and the keyboard going elsewhere end it, what was typed being made
// first. The owner hears of it as a list's owner does
// (`ItemListCapture`), so the panel shows the item being typed.

import AppKit
import MonoplanCore
import MonoplanDnd
import MonoplanDndCore
import MonoplanMacKit
import SwiftUI

/// A day to bring to the top of the Calendar's pane, one picked on the
/// mini calendar: a new `serial` is a new pick, of the same day too.
struct AgendaDayJump: Equatable {
    let serial: Int
    /// `YYYY-MM-DD`.
    let day: String
}

struct AgendaTable: NSViewRepresentable {
    let groups: [AgendaGroup]
    /// The selected item's id, if one is.
    let selected: String?
    /// The model's count of "Today" presses: a new value scrolls back
    /// to Today, or to Overdue above it when something is.
    let todayJumps: Int
    let heading: (AgendaGroup) -> String
    /// A row's content height; the table adds 4 pt above and below,
    /// as a SwiftUI list does.
    let rowHeight: (AgendaEntry) -> CGFloat
    let row: (AgendaEntry) -> AnyView
    /// The selection came down to one row (its panel opens), or to
    /// none or several (it shuts).
    let select: (AgendaEntry?) -> Void
    /// The rows selected, all of one day and in its order, on each
    /// change of them (`ItemList.selectedCount`).
    var selectedCount: ([AgendaEntry]) -> Void = { _ in }
    /// A double-click on a row: its title is edited in the panel
    /// (`MainWindowModel.editTitle`), as in the lists.
    var editTitle: (AgendaEntry) -> Void = { _ in }
    /// The right-click menu for these rows, top to bottom; nil is a
    /// separator.
    let menu: ([AgendaEntry]) -> [RowAction?]
    /// Rows were dragged onto a day (`YYYY-MM-DD`, never Overdue).
    /// Returns those that writes something for: they are then on their
    /// way to another day, and not shown where they were meanwhile.
    var reschedule: ([AgendaEntry], String) -> [AgendaEntry] = { _, _ in [] }
    /// What the row a day's "+" opens tells its owner, for that day
    /// (`YYYY-MM-DD`); nil and no day has a "+".
    var capture: ((String) -> ItemListCapture)?
    /// Counts the submitted items now in the rows (`ItemListCapture`'s
    /// `settled`): on a change the row lets go of the text it held.
    var captureSettled = 0
    /// As `ItemList.reveals`: a change brings the selected row into
    /// view.
    var reveals = 0
    /// The last day picked on the mini calendar since the Calendar came
    /// up: each new one scrolls its header to the top, and a table that
    /// comes up with one opens there and not on Today.
    var dayJump: AgendaDayJump?
    /// The first and last day on screen (`YYYY-MM-DD`), when either
    /// changes: for the mini calendar to shade.
    var visibleDays: (ClosedRange<String>?) -> Void = { _ in }

    /// One line of a row's menu.
    struct RowAction {
        let title: String
        /// A plain key the list pane takes for the same command
        /// (`MainSplit.rowKey`), shown at the line's edge; none when empty.
        var key = ""
        let run: () -> Void
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let coordinator = context.coordinator
        let table = coordinator.table
        table.style = .inset
        table.headerView = nil
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("row"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.backgroundColor = .clear
        table.usesAutomaticRowHeights = false
        table.intercellSpacing = NSSize(width: table.intercellSpacing.width, height: 0)
        table.allowsEmptySelection = true
        table.allowsMultipleSelection = true
        // A day's header scrolls away with its rows: one pinned under
        // the toolbar broke the page's flow for little.
        table.floatsGroupRows = false
        table.dataSource = coordinator
        table.delegate = coordinator
        table.rowMenu = { [weak coordinator] in coordinator?.menu(forRow: $0) }
        table.press = { [weak coordinator] in coordinator?.pressed($0) ?? false }
        table.act = { [weak coordinator] in coordinator?.perform($0) ?? false }
        table.hover = { [weak coordinator] in coordinator?.hover(at: $0) }
        table.direct = { [weak coordinator] in coordinator?.inDraft($0) ?? false }

        let scroll = coordinator.scroll
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.onLayout = { [weak coordinator] in coordinator?.laidOut() }
        NotificationCenter.default.addObserver(
            coordinator, selector: #selector(Coordinator.userScrolled(_:)),
            name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        // The days move under a pointer that stays still.
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            coordinator, selector: #selector(Coordinator.scrolled(_:)),
            name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        coordinator.show()
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.show()
    }

    /// A scroll view that says when it has been laid out: the pane's
    /// insets (the toolbar over it) settle there.
    final class LayoutScrollView: NSScrollView {
        var onLayout: (() -> Void)?

        override func layout() {
            super.layout()
            onLayout?()
        }
    }

    /// A table that asks for the menu of the row under a right-click,
    /// wherever on the row it lands.
    final class MenuTable: NSTableView {
        var rowMenu: ((Int) -> NSMenu?)?

        /// The inset style puts a cell 16 pt in from the row's edge; a
        /// list's row (`ItemRowContent`) has its box 20 pt in. Both
        /// select 10 pt in, so the cells come 4 pt further in either
        /// side: a selected row's box, text and far edge stand where a
        /// list's do. Headers, "Nothing scheduled" and a day's add row
        /// are cells too, and move with them.
        static let cellInset: CGFloat = 4

        override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
            super.frameOfCell(atColumn: column, row: row).insetBy(dx: Self.cellInset, dy: 0)
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            let row = row(at: convert(event.locationInWindow, from: nil))
            return row >= 0 ? rowMenu?(row) : nil
        }

        /// A press the table is given; true when it was taken (and
        /// followed to the button's release), so the table's own
        /// tracking is not run for it.
        var press: ((NSEvent) -> Bool)?

        override func mouseDown(with event: NSEvent) {
            if press?(event) == true { return }
            super.mouseDown(with: event)
        }

        /// One of the lists' keys; true when it was answered.
        var act: ((DndKeyAction) -> Bool)?

        override func keyDown(with event: NSEvent) {
            if let action = event.dndKeyAction, act?(action) == true { return }
            super.keyDown(with: event)
        }

        /// ⌘A arrives here from Edit > Select All.
        override func selectAll(_ sender: Any?) { _ = act?(.selectAll) }

        /// Where the pointer is over the table, in its coordinates;
        /// nil once it has left.
        var hover: ((NSPoint?) -> Void)?
        private var hoverArea: NSTrackingArea?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let hoverArea { removeTrackingArea(hoverArea) }
            let area = NSTrackingArea(
                rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self)
            addTrackingArea(area)
            hoverArea = area
        }

        override func mouseEntered(with event: NSEvent) {
            super.mouseEntered(with: event)
            hover?(convert(event.locationInWindow, from: nil))
        }

        override func mouseMoved(with event: NSEvent) {
            super.mouseMoved(with: event)
            hover?(convert(event.locationInWindow, from: nil))
        }

        override func mouseExited(with event: NSEvent) {
            super.mouseExited(with: event)
            hover?(nil)
        }

        /// A view that takes its own presses at once: the table holds
        /// a text field's back until its row is selected, and the row
        /// being typed into is never selected.
        var direct: ((NSResponder) -> Bool)?

        override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool {
            if direct?(responder) == true { return true }
            return super.validateProposedFirstResponder(responder, for: event)
        }
    }

    /// A menu line that runs a closure.
    private final class ActionItem: NSMenuItem {
        private let run: () -> Void

        init(_ action: RowAction) {
            run = action.run
            super.init(title: action.title, action: #selector(fire(_:)), keyEquivalent: action.key)
            keyEquivalentModifierMask = []
            target = self
        }

        @available(*, unavailable)
        required init(coder: NSCoder) { fatalError("not built from a nib") }

        @objc private func fire(_ sender: Any?) { run() }
    }

    /// One table row.
    private enum Line {
        /// `adds`: the day takes an Add, so its header has the "+".
        case header(day: String, title: String, today: Bool, adds: Bool)
        /// `divided`: a line under it, as between two rows of a day.
        case item(AgendaEntry, day: String, height: CGFloat, divided: Bool)
        /// A day's line when nothing is on it.
        case nothing(day: String)
        /// The row a day's "+" opened, after the day's last.
        case draft(day: String)

        /// The row's identity, and the shape the table laid out: two
        /// lines with the same key have the same kind and place.
        var key: String {
            switch self {
            case .header(let day, _, _, _): return "h/\(day)"
            case .item(let row, let day, _, _): return "i/\(day)/\(row.docId ?? "")/\(row.id)"
            case .nothing(let day): return "n/\(day)"
            case .draft(let day): return "d/\(day)"
            }
        }

        var height: CGFloat {
            switch self {
            // Tight above the label, its old gap kept below it to the
            // line: a day reads close under the one before.
            case .header: return 22
            case .item(_, _, let height, _): return height + 8
            // An item's one-line row, both: the row a day's "+" opens
            // takes an empty day's line with nothing under it moving.
            case .nothing, .draft: return 32
            }
        }

        var entry: AgendaEntry? {
            if case .item(let row, _, _, _) = self { return row }
            return nil
        }

        /// The section the line is in: a day, or Overdue's.
        var day: String {
            switch self {
            case .header(let day, _, _, _), .item(_, let day, _, _), .nothing(let day), .draft(let day):
                return day
            }
        }
    }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var parent: AgendaTable
        let table = MenuTable()
        let scroll = LayoutScrollView()

        private var lines: [Line] = []
        /// The last "Today" press acted on.
        private var jumps: Int
        /// The table has been put on Today once: only the first rows
        /// do it, a reread leaves the scroll where it is.
        private var opened = false
        /// Still being put on Today: every layout puts Today's header
        /// back at the top, until the pane has settled or the user
        /// scrolls.
        private var anchoring = false
        /// The item it opens on, selected before the table was there (a
        /// search hit): in view, if Today's place does not show it.
        private var opensOn: String?
        /// The last `reveals` acted on.
        private var reveals: Int
        /// The last `dayJump` acted on.
        private var dayJumped: AgendaDayJump?
        /// The day the table is opening on, in place of Today.
        private var opensOnDay: String?
        /// The days last given to `visibleDays`, and whether they are
        /// to be read again on the next turn of the run loop.
        private var daysShown: ClosedRange<String>?
        private var readingDays = false
        /// Animated scrolls under way. The days passed on the way are
        /// not read: the mini calendar would page to each month of them.
        private var flights = 0
        /// The table's selection is being set from `picked`.
        private var syncing = false
        /// The rows selected, by line key, over the rows of `pickedDay`.
        private let picked = DndSelection()
        /// The section the selection is in; nil with none.
        private var pickedDay: String?
        /// The items of `picked`, to find them again when the rows
        /// change.
        private var pickedRefs: [ItemRef] = []
        /// The model's selection as last carried into the table, or
        /// told to it.
        private var synced: String?
        /// The rows last given to `selectedCount`; nil before the first.
        private var counted: [ItemRef]?

        init(_ parent: AgendaTable) {
            self.parent = parent
            jumps = parent.todayJumps
            reveals = parent.reveals
            settled = parent.captureSettled
            super.init()
            draftCell.hold(addRow)
            addRow.began = { [weak self] in self?.draftCapture?.began() }
            addRow.typed = { [weak self] in self?.draftCapture?.typed($0) }
            addRow.commit = { [weak self] text, chained, click, escaped in
                guard let self else { return }
                draftCapture?.submitted(text, chained, click, escaped)
                // Return keeps the row for the next item.
                if !chained { closeDraftSoon() }
            }
            addRow.ended = { [weak self] cancelled, click in
                guard let self else { return }
                draftCapture?.ended(cancelled, click)
                closeDraftSoon()
            }
            // Either way the keyboard goes back to the table, and the
            // field's losing it ends the row.
            addRow.leave = { [weak self] _ in
                guard let self else { return }
                table.window?.makeFirstResponder(table)
            }
        }

        deinit { NotificationCenter.default.removeObserver(self) }

        // MARK: Rows

        /// The groups as the engine shaped them (`Engine.calendar`:
        /// Overdue its own group, the empty days already in or out).
        private func build() -> [Line] {
            var lines: [Line] = []
            var days: Set<String> = []
            func items(_ rows: [AgendaEntry], day: String) {
                for (index, row) in rows.enumerated() {
                    lines.append(.item(
                        row, day: day, height: parent.rowHeight(row),
                        divided: index < rows.count - 1))
                }
            }
            // A day takes an Add from Today on: Overdue has no day to
            // plan onto, and a day gone by is not one to plan (the
            // web's `canAdd`). Days are `YYYY-MM-DD`, so they compare
            // as text.
            let today = parent.capture == nil ? nil : parent.groups.first { $0.today && !$0.overdue }?.day
            for group in parent.groups {
                if group.overdue {
                    guard !group.rows.isEmpty, days.insert(Self.overdueDay).inserted else { continue }
                    lines.append(.header(
                        day: Self.overdueDay, title: String(localized: "Overdue"), today: false, adds: false))
                    items(group.rows, day: Self.overdueDay)
                    continue
                }
                guard days.insert(group.day).inserted else { continue }
                let adds = today.map { group.day >= $0 } ?? false
                let drafting = adds && draft == group.day
                lines.append(.header(
                    day: group.day, title: parent.heading(group), today: group.today, adds: adds))
                if group.rows.isEmpty, !drafting {
                    lines.append(.nothing(day: group.day))
                }
                items(group.rows, day: group.day)
                if drafting {
                    // The day's last row has its line, over the one
                    // being typed.
                    if case .item(let row, let day, let height, _)? = lines.last {
                        lines[lines.count - 1] = .item(row, day: day, height: height, divided: true)
                    }
                    lines.append(.draft(day: group.day))
                }
            }
            return lines
        }

        /// The Overdue section's place in a line's key, where a day's
        /// date is for the others.
        private static let overdueDay = "overdue"

        /// Show the parent's days. The same rows in the same places
        /// are rewritten where they are (a hosted cell built again is
        /// the slow path: `spec/mac-dnd-plan.md`); anything else
        /// reloads, holding the row at the top of the pane in place.
        func show() {
            let lines = build()
            let same = lines.count == self.lines.count
                && zip(lines, self.lines).allSatisfy { $0.key == $1.key && $0.height == $1.height }
            if same {
                self.lines = lines
                for index in visibleRows() {
                    if let cell = table.view(atColumn: 0, row: index, makeIfNecessary: false) {
                        fill(cell, lines[index], selected: table.isRowSelected(index))
                    }
                }
            } else {
                let held = anchoring ? nil : topRow()
                // The dropped rows have landed (or the rows are others).
                landing = []
                change(to: lines)
                if let held { restore(held) }
            }
            syncSelection()
            // The item Return sent is in these rows.
            if settled != parent.captureSettled {
                settled = parent.captureSettled
                addRow.settle()
            }

            if !opened, anchorRow() != nil {
                opened = true
                anchoring = true
                opensOn = parent.selected
                scroll.needsLayout = true
            }
            readDaysSoon()
            if jumps != parent.todayJumps {
                jumps = parent.todayJumps
                anchoring = false
                putTodayAtTop(animated: true)
            }
            if dayJumped != parent.dayJump {
                dayJumped = parent.dayJump
                if let day = dayJumped?.day {
                    if anchoring {
                        opensOnDay = day
                        opensOn = nil
                        scroll.needsLayout = true
                    } else {
                        putAtTop(headerRow(of: day), animated: true)
                    }
                }
            }
            if reveals != parent.reveals {
                reveals = parent.reveals
                if anchoring {
                    opensOnDay = nil
                    opensOn = parent.selected
                    scroll.needsLayout = true
                } else if let id = parent.selected {
                    reveal(id, animated: true)
                }
            }
        }

        /// Put `next` in the table by taking out the lines that left
        /// and putting in the ones that came, the rest staying as they
        /// are. `reloadData` builds every hosted row in view again,
        /// near 2 ms each (45 ms for a pane of 25, measured
        /// 2026-11-23): a row moved to another day was that long in
        /// arriving. Here only the lines that came are built.
        private func change(to next: [Line]) {
            let old = lines
            let difference = next.map(\.key).difference(from: old.map(\.key))
            // Nothing to keep (the first rows, another account's): a
            // reload is the same work.
            guard !old.isEmpty, difference.count < old.count else {
                lines = next
                table.reloadData()
                return
            }
            var removed = IndexSet(), inserted = IndexSet()
            for step in difference {
                switch step {
                case .remove(let offset, _, _): removed.insert(offset)
                case .insert(let offset, _, _): inserted.insert(offset)
                }
            }
            // A selected line that leaves takes the table's selection
            // with it; that is not the user's doing, and `show` puts
            // the selection back by id.
            syncing = true
            table.beginUpdates()
            lines = next
            // Removals count in the old lines, insertions in the new.
            table.removeRows(at: removed, withAnimation: [])
            table.insertRows(at: inserted, withAnimation: [])
            table.endUpdates()
            syncing = false

            // A line that stayed may be another height now (a row that
            // gained its second line of small print).
            var heights: [String: CGFloat] = [:]
            for line in old { heights[line.key] = line.height }
            var resized = IndexSet()
            for (index, line) in next.enumerated() where !inserted.contains(index) {
                if let was = heights[line.key], was != line.height { resized.insert(index) }
            }
            // The first heading is the taller one (`topPad`): another
            // line leads now, so both it and the one that led change.
            if let led = old.first?.key, let leads = next.first?.key, led != leads {
                if !inserted.contains(0) { resized.insert(0) }
                if let index = next.firstIndex(where: { $0.key == led }), !inserted.contains(index) {
                    resized.insert(index)
                }
            }
            if !resized.isEmpty { table.noteHeightOfRows(withIndexesChanged: resized) }
            for index in visibleRows() {
                if let cell = table.view(atColumn: 0, row: index, makeIfNecessary: false) {
                    fill(cell, lines[index], selected: table.isRowSelected(index))
                }
            }
            markRows()
        }

        private func visibleRows() -> Range<Int> {
            let range = table.rows(in: table.visibleRect)
            return range.location..<min(range.location + range.length, lines.count)
        }

        func numberOfRows(in tableView: NSTableView) -> Int { lines.count }

        /// Over the first day's heading, on top of the 10 pt the
        /// table's style leaves there: its label is then centred 24 pt
        /// under the bar, on the line the sidebar's first row, a
        /// list's and the panel's status row share (`ItemList.topPad`).
        /// The heading's label hangs from its bottom, so a taller row
        /// is room above it.
        static let topPad: CGFloat = 5

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            let line = lines[row]
            if row == 0, case .header = line { return line.height + Self.topPad }
            return line.height
        }

        func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
            if case .header = lines[row] { return true }
            return false
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let line = lines[row]
            let cell: NSView
            if case .header = line {
                cell = tableView.makeView(withIdentifier: HeaderCell.identifier, owner: nil) ?? HeaderCell()
            } else if case .draft = line {
                // The one row being typed into: never a recycled cell.
                cell = draftCell
            } else {
                cell = tableView.makeView(withIdentifier: HostCell.identifier, owner: nil) ?? HostCell()
            }
            fill(cell, line, selected: tableView.isRowSelected(row))
            return cell
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            tableView.makeView(withIdentifier: RowView.identifier, owner: nil) as? RowView ?? RowView()
        }

        /// A row view came into use (scrolled into view, a reload): it
        /// may be a recycled one, so its drag marks are set every time.
        func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
            mark(rowView, row: row)
            (rowView as? RowView)?.menuTarget = row < lines.count && menuTargets.contains(lines[row].key)
        }

        /// `selected`: the row is the selected one, which has no line
        /// under it (it would cross the selection's ground).
        private func fill(_ cell: NSView, _ line: Line, selected: Bool) {
            switch line {
            case .header(let day, let title, let today, let adds):
                guard let cell = cell as? HeaderCell else { return }
                cell.label.stringValue = title
                cell.label.textColor = today || day == Self.overdueDay ? NSColor.today : .textPrimary
                cell.show(
                    add: adds ? String(localized: "Add item on \(title)") : nil,
                    visible: hovered == day,
                    lit: hovered == day && onAdd
                ) { [weak self] in self?.beginDraft(on: day) }
            case .item(let row, _, _, let divided):
                (cell as? HostCell)?.show(parent.row(row), divided: divided && !selected)
            case .nothing:
                (cell as? HostCell)?.show(
                    AnyView(Text("Nothing scheduled").italic().foregroundStyle(.textMuted)
                        .frame(maxWidth: .infinity, alignment: .leading)),
                    divided: false)
            case .draft:
                break
            }
        }

        // MARK: A day's Add

        /// The day whose row for a new item is open.
        private var draft: String?
        /// Tells one opening of the row from the next: a close asked
        /// for by one is not the next one's.
        private var draftSerial = 0
        /// The day the pointer is on; its header shows the "+".
        private var hovered: String?
        /// The pointer is on that header's "+" itself, which then has
        /// a ground of its own.
        private var onAdd = false
        /// The owner's count of landed items last seen.
        private var settled: Int
        private let addRow = ItemAddRow(edge: PanelBox.inset)
        private let draftCell = DraftCell()

        private var draftCapture: ItemListCapture? {
            draft.flatMap { parent.capture?($0) }
        }

        /// A day's "+" was pressed: the row to type into opens at the
        /// end of that day and takes the keyboard.
        private func beginDraft(on day: String) {
            guard parent.capture != nil else { return }
            if draft == day, lines.contains(where: { $0.key == "d/\(day)" }) {
                addRow.focus()
                return
            }
            // Another day's row is open: what was typed there is that
            // day's item, made as the keyboard leaves it.
            if draft != nil, addRow.isEditing { table.window?.makeFirstResponder(table) }
            draftSerial += 1
            draft = day
            // The table is the user's now, not the opening scroll's.
            anchoring = false
            show()
            guard let row = lines.firstIndex(where: { $0.key == "d/\(day)" }) else {
                draft = nil
                return
            }
            table.scrollRowToVisible(row)
            _ = table.view(atColumn: 0, row: row, makeIfNecessary: true)
            // The capture takes the panel, so no row stays selected. Let
            // go of here, before the field has the keyboard: the table
            // ends any typing in it when its selection changes, which
            // shut the row as the model's own deselect came round. The
            // model is not told: it goes back to its item if the
            // capture is dropped.
            clearPicks()
            addRow.focus()
        }

        /// The row is done with. Not inside the field's own call: the
        /// keyboard may be leaving because the table is taking the row
        /// out, or in the middle of a press the table is following.
        private func closeDraftSoon() {
            let serial = draftSerial
            DispatchQueue.main.async { [weak self] in
                guard let self, serial == draftSerial, draft != nil else { return }
                draft = nil
                show()
            }
        }

        /// `responder` is of the row being typed into.
        fileprivate func inDraft(_ responder: NSResponder) -> Bool {
            guard draft != nil, let view = responder as? NSView else { return false }
            return view.isDescendant(of: draftCell)
        }

        /// The pointer is at `point` of the table, or off it.
        fileprivate func hover(at point: NSPoint?) {
            var day: String?
            var add = false
            if let point {
                let row = table.row(at: point)
                if row >= 0, row < lines.count {
                    day = lines[row].day
                    if case .header = lines[row],
                       let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? HeaderCell {
                        add = cell.addContains(cell.convert(point, from: table))
                    }
                }
            }
            guard day != hovered || add != onAdd else { return }
            hovered = day
            onAdd = add
            for index in visibleRows() {
                guard case .header = lines[index],
                      let cell = table.view(atColumn: 0, row: index, makeIfNecessary: false) else { continue }
                fill(cell, lines[index], selected: false)
            }
        }

        @objc fileprivate func scrolled(_ notification: Notification) {
            readDaysSoon()
            guard let window = table.window, window.isKeyWindow else { return }
            let point = table.convert(window.mouseLocationOutsideOfEventStream, from: nil)
            hover(at: table.visibleRect.contains(point) ? point : nil)
        }

        // MARK: Selection

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            lines[row].entry != nil
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            // The line under a row goes with its selection.
            for index in visibleRows() {
                if let cell = table.view(atColumn: 0, row: index, makeIfNecessary: false) {
                    fill(cell, lines[index], selected: table.isRowSelected(index))
                }
            }
            guard !syncing else { return }
            // Not a press or a key, which are `picked`'s: VoiceOver
            // selects rows of the table itself. Kept to one day too.
            let row = table.selectedRow
            let day = row >= 0 && row < lines.count ? lines[row].day : nil
            let keys = table.selectedRowIndexes.filter { $0 < lines.count && lines[$0].day == day }
                .map { lines[$0].key }
            pick {
                use(day: day)
                picked.setSelectedKeys(keys)
            }
            showPicks()
        }

        /// The keys of a section's rows, top to bottom.
        private func keys(on day: String?) -> [String] {
            guard let day else { return [] }
            return lines.filter { $0.day == day && $0.entry != nil }.map(\.key)
        }

        private func use(day: String?) {
            pickedDay = day
            picked.updateOrder(keys(on: day))
        }

        /// `line` alone, in its day.
        private func only(_ line: Line) {
            use(day: line.day)
            picked.selectOnly(line.key)
        }

        private var pickedEntries: [AgendaEntry] {
            let keys = picked.selectedKeySet
            return keys.isEmpty ? [] : lines.filter { keys.contains($0.key) }.compactMap(\.entry)
        }

        /// The user's change of the selection: drawn, and told to the
        /// owner.
        private func pick(_ change: () -> Void) {
            let was = picked.selectedKeys
            change()
            guard picked.selectedKeys != was else { return }
            if !picked.hasSelection { use(day: nil) }
            landingDay = nil
            let entries = pickedEntries
            pickedRefs = entries.map(Self.ref)
            showPicks()
            let one = entries.count == 1 ? entries[0] : nil
            synced = one?.id
            parent.select(one)
            count()
        }

        private static func ref(_ entry: AgendaEntry) -> ItemRef {
            ItemRef(workspace: entry.docId, id: entry.id)
        }

        /// The selection is dropped with the model not asked.
        private func clearPicks() {
            picked.clear()
            use(day: nil)
            pickedRefs = []
            showPicks()
            count()
        }

        private func count() {
            guard counted != pickedRefs else { return }
            counted = pickedRefs
            parent.selectedCount(pickedEntries)
        }

        /// The table's selection put on `picked`'s rows.
        private func showPicks() {
            let keys = picked.selectedKeySet
            let rows = keys.isEmpty
                ? IndexSet() : IndexSet(lines.indices.filter { keys.contains(lines[$0].key) })
            if table.selectedRowIndexes != rows {
                syncing = true
                table.selectRowIndexes(rows, byExtendingSelection: false)
                syncing = false
            }
            markRows()
        }

        /// One of the lists' keys (`dndKeyAction`), as the web's agenda
        /// answers them.
        fileprivate func perform(_ action: DndKeyAction) -> Bool {
            guard drag == nil else { return true }
            var goal: String?
            func extend(_ key: String?) {
                guard let key else { return }
                picked.extendActive(key)
                goal = key
            }
            func alone(_ key: String?) {
                guard let key else { return }
                picked.selectOnly(key)
                goal = key
            }
            switch action {
            // The days order the rows: nothing to move.
            case .moveSelection:
                return true
            case .clear:
                // With none selected Escape is the window's.
                guard picked.hasSelection else { return false }
                pick { picked.clear() }
                return true
            case .selectAll:
                // The selection's day; never every day there is.
                if picked.hasSelection { pick { picked.selectAll() } }
                return true
            case .navigate(let dir), .extend(let dir):
                if let active = picked.activeBlock, case .extend = action {
                    pick { extend(dir == .down ? picked.next(active.to) : picked.prev(active.to)) }
                } else if let line = step(dir) {
                    pick {
                        only(line)
                        goal = line.key
                    }
                }
            case .selectOnlyFirst: pick { alone(picked.first) }
            case .selectOnlyLast: pick { alone(picked.last) }
            case .extendToFirst: pick { extend(picked.first) }
            case .extendToLast: pick { extend(picked.last) }
            }
            if let goal, let row = lines.firstIndex(where: { $0.key == goal }) {
                anchoring = false
                table.scrollRowToVisible(row)
            }
            return true
        }

        /// The row plain ↑ or ↓ goes to: the next on the page, on to
        /// another day. With none selected, ↓ enters at Overdue or
        /// Today, not at the first day gone by, and ↑ just above them.
        private func step(_ dir: DndDirection) -> Line? {
            let rows = lines.indices.filter { lines[$0].entry != nil }
            let from = dir == .down ? picked.bottom : picked.top
            guard let from, let at = lines.firstIndex(where: { $0.key == from }) else {
                let anchor = anchorRow() ?? 0
                let row = dir == .down
                    ? rows.first { $0 > anchor }
                    : rows.last { $0 < anchor } ?? rows.last
                return row.map { lines[$0] }
            }
            return (dir == .down ? rows.first { $0 > at } : rows.last { $0 < at }).map { lines[$0] }
        }

        /// An item row's menu, for a right-click on it: the menu is
        /// for that row's item, the selection is left alone, and the
        /// row is outlined until the menu closes; on a selected row it
        /// is the selection's (the lists' rows do the same,
        /// `DndListView`).
        fileprivate func menu(forRow row: Int) -> NSMenu? {
            guard row < lines.count, let entry = lines[row].entry else { return nil }
            let key = lines[row].key
            let onPicks = picked.isSelected(key)
            let actions = parent.menu(onPicks ? pickedEntries : [entry])
            guard !actions.isEmpty else { return nil }
            let menu = NSMenu()
            menu.autoenablesItems = false
            menu.items = actions.map { $0.map(ActionItem.init) ?? .separator() }
            setMenuTargets(onPicks ? picked.selectedKeySet : [key])
            if let menuCloseObserver { NotificationCenter.default.removeObserver(menuCloseObserver) }
            menuCloseObserver = NotificationCenter.default.addObserver(
                forName: NSMenu.didEndTrackingNotification, object: menu, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let observer = self.menuCloseObserver {
                        NotificationCenter.default.removeObserver(observer)
                    }
                    self.menuCloseObserver = nil
                    self.setMenuTargets([])
                }
            }
            return menu
        }

        /// The lines a context menu is open for, by key: outlined.
        private var menuTargets: Set<String> = []
        private var menuCloseObserver: NSObjectProtocol?

        private func setMenuTargets(_ keys: Set<String>) {
            guard keys != menuTargets else { return }
            menuTargets = keys
            table.enumerateAvailableRowViews { rowView, row in
                (rowView as? RowView)?.menuTarget = row < lines.count && keys.contains(lines[row].key)
            }
        }

        /// The selection carried over to the rows as they are now, and
        /// put on the model's item when that is what changed (a search
        /// hit opened, the panel shut). Several rows selected are the
        /// table's own state, with no item in the panel, and are left
        /// alone.
        private func syncSelection() {
            settlePicks()
            if let id = parent.selected {
                // Looked for again with the next rows when it is not in
                // these (one just made).
                if id != synced || !picked.hasSelection {
                    if pickedRefs.count == 1, pickedRefs[0].id == id {
                        synced = id
                    } else if let line = firstLine(where: { $0.entry?.id == id }) {
                        only(lines[line])
                        synced = id
                    } else {
                        picked.clear()
                        use(day: nil)
                    }
                }
            } else if synced != nil {
                synced = nil
                if pickedRefs.count == 1 {
                    picked.clear()
                    use(day: nil)
                }
            }
            pickedRefs = pickedEntries.map(Self.ref)
            showPicks()
            // Told after this view update, not inside it.
            if counted != pickedRefs {
                DispatchQueue.main.async { [weak self] in self?.count() }
            }
        }

        /// The line that stands for an item with several: its first, and
        /// for a repeating event its next from today on, not one of a
        /// year ago.
        private func firstLine(where matches: (Line) -> Bool) -> Int? {
            let today = parent.groups.first { $0.today && !$0.overdue }?.day ?? ""
            return lines.firstIndex { matches($0) && ($0.entry?.repeats == nil || $0.day >= today) }
                ?? lines.firstIndex(where: matches)
        }

        // MARK: Drag

        /// The selection over the rows as they are now: what is still
        /// on its day stays selected, and items that all left it (an
        /// edit, a drop) are followed to the day they are on.
        private func settlePicks() {
            use(day: pickedDay)
            guard !pickedRefs.isEmpty else { return }
            let refs = pickedRefs
            func holds(_ line: Line) -> Bool { line.entry.map { refs.contains(Self.ref($0)) } ?? false }
            let day = [landingDay, pickedDay].compactMap { $0 }.first { day in
                lines.contains { $0.day == day && holds($0) }
            } ?? firstLine(where: holds).map { lines[$0].day }
            if day == landingDay { landingDay = nil }
            let keys = lines.filter { $0.day == day && holds($0) }.map(\.key)
            if day != pickedDay || picked.selectedKeys != keys {
                use(day: day)
                if keys.isEmpty { picked.clear() } else { picked.setSelectedKeys(keys) }
            }
            pickedRefs = pickedEntries.map(Self.ref)
        }

        /// The travel that turns a press into a drag: the web's
        /// `DRAG_START_PX`.
        private static let dragStart: CGFloat = 4

        /// Rows in the air.
        private struct Drag {
            /// The dragged lines: their rows are faint while they are up.
            let lines: [Line]
            let keys: Set<String>
            let overlay: DndDragOverlay?
            /// The pointer, in the window's coordinates.
            var pointer: NSPoint
            /// The day the rows would land on.
            var day: String?
        }

        private var drag: Drag?
        /// The keys of lines dropped on another day whose write has
        /// not come back as rows yet. They are hidden until then: the
        /// write is off the main thread, and a row shown again where
        /// it was reads as the drop undone for a frame or two.
        private var landing: Set<String> = []
        /// The day they were dropped on: the selection goes there with
        /// them.
        private var landingDay: String?
        private var autoscroll = DndAutoscroll(buffer: 48)
        private var link: CADisplayLink?
        private var lastTick: CFTimeInterval = 0

        /// A press on the table, taken here whole. On an item's row
        /// with no modifier the row is selected at once, as a click
        /// does (one of several selected only when the button comes up:
        /// the press may be a drag of them all), and the pointer is
        /// followed until then, as a drag once it has travelled
        /// `dragStart`. ⇧ and ⌘ build on the selection within its day
        /// and start afresh on another; a press on no item clears it.
        /// The events are read here, not left to `mouseDragged` /
        /// `mouseUp`: a press can reach the table through a hosted
        /// SwiftUI row, and where the rest of it would be delivered
        /// then is not the table's to say.
        fileprivate func pressed(_ event: NSEvent) -> Bool {
            // A Control-click is the menu's.
            guard !event.modifierFlags.contains(.control), let window = table.window else { return false }
            window.makeFirstResponder(table)
            let row = table.row(at: table.convert(event.locationInWindow, from: nil))
            guard row >= 0, row < lines.count, lines[row].entry != nil else {
                pick { picked.clear() }
                return true
            }
            let line = lines[row]
            let mods = event.dndModifiers
            let modified = !mods.isDisjoint(with: [.shift, .command])
            if modified, picked.hasSelection, line.day == pickedDay {
                pick {
                    if mods.contains(.shift) { picked.extendActive(line.key) } else { picked.toggle(line.key) }
                }
            } else if modified || !picked.isSelected(line.key) {
                pick { only(line) }
            }
            // A multi-day span drags by its first row shown only (the
            // web's `data-span-tail`): a later day's row picks up
            // nothing.
            let armed = !modified && !isSpanTail(row)

            let start = event.locationInWindow
            var cancelled = false
            while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .keyDown]) {
                switch next.type {
                case .leftMouseDragged:
                    let point = next.locationInWindow
                    if drag == nil {
                        guard armed, !cancelled,
                              hypot(point.x - start.x, point.y - start.y) >= Self.dragStart else { continue }
                        beginDrag(grabbed: line, from: start, in: window)
                    }
                    moveDrag(to: point)
                case .leftMouseUp:
                    let clicked = drag == nil && !modified && !cancelled
                    if clicked { pick { picked.selectOnly(line.key) } }
                    endDrag(commit: true)
                    if clicked, next.clickCount == 2, let entry = line.entry { parent.editTitle(entry) }
                    return true
                case .keyDown:
                    // Escape puts the rows back; the button is still
                    // down, so the press is followed to its release.
                    // Any other key is not for rows in the air.
                    if next.keyCode == 53, drag != nil {
                        cancelled = true
                        endDrag(commit: false)
                    }
                default:
                    break
                }
            }
            endDrag(commit: false)
            return true
        }

        /// The row is a multi-day item's, and not its first shown.
        private func isSpanTail(_ row: Int) -> Bool {
            guard let entry = lines[row].entry, let span = entry.span else { return false }
            // Every occurrence of a repeating event has a first day of
            // its own.
            if entry.repeats != nil { return span.day > 1 }
            let ref = Self.ref(entry)
            return lines.firstIndex { $0.entry.map(Self.ref) == ref } != row
        }

        /// A row as drawn (the part the selection covers), at the top
        /// of an image the size of the grabbed one: the stack's rows
        /// are all one size, the table's are not.
        private func snapshot(_ rowView: NSTableRowView, size: NSSize) -> CGImage? {
            let rect = rowView.bounds.insetBy(dx: RowView.inset, dy: 0)
            guard rect.width > 0, rect.height > 0, size.width > 0, size.height > 0,
                  let rep = rowView.bitmapImageRepForCachingDisplay(in: rect) else { return nil }
            rowView.cacheDisplay(in: rect, to: rep)
            guard let image = rep.cgImage, rect.size != size else { return rep.cgImage }
            let scale = CGFloat(image.width) / rect.width
            let height = size.height * scale
            guard let context = CGContext(
                data: nil, width: Int(size.width * scale), height: Int(height), bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return image }
            context.draw(image, in: CGRect(
                x: 0, y: height - CGFloat(image.height), width: CGFloat(image.width), height: CGFloat(image.height)))
            return context.makeImage()
        }

        /// The selected rows are picked up by one of them, less any
        /// later day of a span, which stays put.
        private func beginDrag(grabbed: Line, from start: NSPoint, in window: NSWindow) {
            let selected = picked.selectedKeySet
            let rows = lines.indices.filter { selected.contains(lines[$0].key) && !isSpanTail($0) }
            var overlay: DndDragOverlay?
            if let index = lines.firstIndex(where: { $0.key == grabbed.key }),
               let rowView = table.rowView(atRow: index, makeIfNecessary: false) {
                // The part of the row the selection covers.
                let rect = rowView.bounds.insetBy(dx: RowView.inset, dy: 0)
                // The grabbed row leads the stack.
                let snapshots = ([index] + rows.filter { $0 != index }).prefix(3)
                    .compactMap { table.rowView(atRow: $0, makeIfNecessary: false) }
                    .compactMap { snapshot($0, size: rect.size) }
                var background = NSColor.surface1.cgColor
                var accent = NSColor.accent.cgColor
                var badgeInk = NSColor.surface1.cgColor
                table.effectiveAppearance.performAsCurrentDrawingAppearance {
                    background = NSColor.surface1.cgColor
                    accent = NSColor.accent.cgColor
                    badgeInk = NSColor.surface1.cgColor
                }
                overlay = DndDragOverlay(
                    parent: window,
                    snapshots: snapshots,
                    itemSize: rect.size,
                    totalCount: rows.count,
                    cursor: window.convertPoint(toScreen: start),
                    grabRect: window.convertToScreen(rowView.convert(rect, to: nil)),
                    radius: RowView.radius,
                    background: background,
                    badgeColor: accent,
                    badgeTextColor: badgeInk,
                    shadow: .token,
                    badgeText: rows.count > 1 ? "\(rows.count)" : nil)
            }
            let dragged = rows.map { lines[$0] }
            drag = Drag(
                lines: dragged, keys: Set(dragged.map(\.key)), overlay: overlay, pointer: start, day: nil)
            // The table is the user's now, not the opening scroll's.
            anchoring = false
            markRows()
            lastTick = 0
            let link = table.displayLink(target: self, selector: #selector(tick(_:)))
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        private func moveDrag(to point: NSPoint) {
            guard drag != nil, let window = table.window else { return }
            drag?.pointer = point
            drag?.overlay?.update(cursor: window.convertPoint(toScreen: point))
            autoscroll.update(pointer: viewportPoint(point), viewport: viewport())
            retarget()
        }

        /// The drag is over: let go on a day (`commit`), or put back.
        private func endDrag(commit: Bool) {
            guard let drag else { return }
            self.drag = nil
            drag.overlay?.stop()
            autoscroll.stop()
            link?.invalidate()
            link = nil
            if commit, let day = drag.day {
                let moving = parent.reschedule(drag.lines.compactMap(\.entry), day).map(Self.ref)
                let keys = Set(drag.lines.filter { $0.entry.map { moving.contains(Self.ref($0)) } ?? false }.map(\.key))
                if !keys.isEmpty {
                    landing = keys
                    landingDay = day
                    // A write that failed lands nothing: the rows come
                    // back.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                        guard let self, landing == keys else { return }
                        landing = []
                        landingDay = nil
                        markRows()
                    }
                }
            }
            markRows()
        }

        /// One frame of a drag: the edge scroll, the stack closing on
        /// the pointer, and the day under a pointer that may not have
        /// moved while the days did.
        @objc private func tick(_ link: CADisplayLink) {
            let dt = lastTick == 0 ? 1.0 / 60 : link.timestamp - lastTick
            lastTick = link.timestamp
            let step = min(max(dt, 0), 0.05)
            let delta = autoscroll.step(dt: step)
            if delta != 0 {
                scrollTo(y: scroll.contentView.bounds.origin.y + delta, animated: false)
            }
            drag?.overlay?.step(dt: step)
            retarget()
        }

        /// `point` (the window's) as the dnd parts take one: from the
        /// pane's top left, y down, not scrolled.
        private func viewportPoint(_ point: NSPoint) -> CGPoint {
            let p = scroll.convert(point, from: nil)
            return CGPoint(x: p.x, y: scroll.isFlipped ? p.y : scroll.bounds.height - p.y)
        }

        private func viewport() -> DndViewport {
            DndViewport(
                scrollTop: scroll.contentView.bounds.origin.y,
                width: scroll.bounds.width, height: scroll.bounds.height,
                topInset: scroll.contentInsets.top)
        }

        /// The day whose section is under `point` (the window's): its
        /// header, its rows or its empty line. Any day takes a drop,
        /// one gone by included; Overdue is not a day. Nil off the
        /// pane, under the toolbar and past the last row.
        private func day(at point: NSPoint) -> String? {
            let p = viewportPoint(point)
            guard p.x >= 0, p.x <= scroll.bounds.width,
                  p.y >= scroll.contentInsets.top, p.y <= scroll.bounds.height else { return nil }
            let row = table.row(at: table.convert(point, from: nil))
            guard row >= 0, row < lines.count else { return nil }
            let day = lines[row].day
            return day == Self.overdueDay ? nil : day
        }

        private func retarget() {
            guard let drag else { return }
            let day = self.day(at: drag.pointer)
            guard day != drag.day else { return }
            self.drag?.day = day
            markRows()
        }

        /// Every row view in use takes its drag marks.
        private func markRows() {
            table.enumerateAvailableRowViews { rowView, row in self.mark(rowView, row: row) }
        }

        /// The row's place in a run of selected rows, and its part in
        /// the drag: faint when it is in the air, tinted when its day
        /// is where the drop would land (the tint's corners are the
        /// section's, so the day reads as one block).
        private func mark(_ rowView: NSTableRowView, row: Int) {
            guard let rowView = rowView as? RowView else { return }
            func isPicked(_ row: Int) -> Bool { lines.indices.contains(row) && picked.isSelected(lines[row].key) }
            rowView.joins = RowView.Joins(above: isPicked(row - 1), below: isPicked(row + 1))
            guard let drag, row >= 0, row < lines.count else {
                let hidden = row >= 0 && row < lines.count && landing.contains(lines[row].key)
                rowView.alphaValue = hidden ? 0 : 1
                rowView.faint = false
                rowView.drop = nil
                return
            }
            let line = lines[row]
            // Not the row view's own alpha: its part of the day's
            // outline stays at full strength.
            rowView.alphaValue = 1
            rowView.faint = drag.keys.contains(line.key)
            if line.day == drag.day {
                let first = row == 0 || lines[row - 1].day != line.day
                let last = row == lines.count - 1 || lines[row + 1].day != line.day
                rowView.drop = RowView.Drop(first: first, last: last)
            } else {
                rowView.drop = nil
            }
        }

        // MARK: Scroll

        /// The header the table opens on and "Today" comes back to:
        /// Overdue's when it is there (it sits right above Today's),
        /// else Today's.
        private func anchorRow() -> Int? {
            lines.firstIndex {
                if case .header(let day, _, let today, _) = $0 { return today || day == Self.overdueDay }
                return false
            }
        }

        /// The pane was laid out: while the table is still opening,
        /// Today's header goes back to the top. Half a second after
        /// the first layout in a window the scroll is the user's.
        fileprivate func laidOut() {
            readDaysSoon()
            guard anchoring else { return }
            putInPlace()
            guard scroll.window != nil, !settling else { return }
            settling = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, anchoring else { return }
                putInPlace()
                anchoring = false
            }
        }

        private var settling = false

        @objc fileprivate func userScrolled(_ notification: Notification) {
            anchoring = false
        }

        /// Where the table opens: on Today, on a day picked
        /// (`opensOnDay`), or on `opensOn`.
        private func putInPlace() {
            if let day = opensOnDay, let row = headerRow(of: day) {
                putAtTop(row, animated: false)
            } else {
                putTodayAtTop(animated: false)
            }
            if let opensOn { reveal(opensOn, animated: false) }
        }

        /// Scroll the item's row (its first, over several days) to the
        /// middle of the pane, unless it is in view already.
        private func reveal(_ id: String, animated: Bool) {
            guard let row = lines.firstIndex(where: {
                $0.entry?.id == id && $0.entry?.repeats != nil && picked.isSelected($0.key)
            }) ?? firstLine(where: { $0.entry?.id == id }) else { return }
            let rect = table.rect(ofRow: row), bounds = scroll.contentView.bounds
            let inset = scroll.contentInsets.top
            guard rect.minY < bounds.minY + inset || rect.maxY > bounds.maxY else { return }
            scrollTo(y: rect.midY - (bounds.height + inset) / 2, animated: animated)
        }

        /// Put Today's header (Overdue's, when it is there) at the top
        /// of the pane, its label centred `line` under the toolbar:
        /// where the first day's heading rests with the table unscrolled
        /// (`topPad`), on the line the other panes' first rows share.
        /// The label's middle is 13 pt over its row's bottom (16 pt of
        /// text, 5 pt up: `HeaderCell`). What shows over the header is
        /// the gap the table's style leaves above a day, nothing of
        /// the day before. Rows have fixed heights, so the place is
        /// exact.
        private func putTodayAtTop(animated: Bool) { putAtTop(anchorRow(), animated: animated) }

        /// A day's own header.
        private func headerRow(of day: String) -> Int? {
            lines.firstIndex {
                if case .header(day, _, _, _) = $0 { return true }
                return false
            }
        }

        private func putAtTop(_ row: Int?, animated: Bool) {
            guard let row else { return }
            let middle = table.rect(ofRow: row).maxY - 13
            scrollTo(y: middle - Self.line - scroll.contentInsets.top, animated: animated)
        }

        /// Less of a day than this on screen does not count as shown
        /// (all of a shorter one does): the web's `RANGE_MIN_SHOWN`.
        private static let leastShown: CGFloat = 24

        /// Read the days on screen once this turn is over: a scroll
        /// says so many times a frame, and a change of rows comes from
        /// inside SwiftUI's update, where the model is not to be set.
        private func readDaysSoon() {
            guard !readingDays else { return }
            readingDays = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                readingDays = false
                // Nor are the first rows' before they are put on Today.
                guard scroll.window != nil, flights == 0, !anchoring || settling else { return }
                let now = visibleDays()
                guard now != daysShown else { return }
                daysShown = now
                parent.visibleDays(now)
            }
        }

        /// The first and last day with a section on screen, under the
        /// toolbar's edge. Overdue is not a day.
        private func visibleDays() -> ClosedRange<String>? {
            let clip = scroll.contentView.bounds
            let top = clip.minY + scroll.contentInsets.top, bottom = clip.maxY
            let rows = visibleRows()
            guard !rows.isEmpty else { return nil }
            // A day's whole height counts the lines of it off screen.
            func shown(_ day: String, from row: Int) -> Bool {
                var first = row, last = row
                while first > 0, lines[first - 1].day == day { first -= 1 }
                while last < lines.count - 1, lines[last + 1].day == day { last += 1 }
                let minY = table.rect(ofRow: first).minY, maxY = table.rect(ofRow: last).maxY
                return min(maxY, bottom) - max(minY, top) >= min(Self.leastShown, maxY - minY)
            }
            func counts(_ row: Int) -> Bool {
                let day = lines[row].day
                return day != Self.overdueDay && shown(day, from: row)
            }
            guard let first = rows.first(where: counts), let last = rows.last(where: counts) else { return nil }
            return lines[first].day...lines[last].day
        }

        /// From the toolbar's edge to the middle of a pane's first row.
        private static let line: CGFloat = 24

        private func scrollTo(y: CGFloat, animated: Bool) {
            let clip = scroll.contentView
            var bounds = clip.bounds
            bounds.origin.y = y
            // Not past the end: a table shorter than the pane from
            // Today on rests on its last row.
            let origin = clip.constrainBoundsRect(bounds).origin
            guard abs(origin.y - clip.bounds.origin.y) > 0.5 else { return }
            if animated {
                flights += 1
                NSAnimationContext.runAnimationGroup({ context in
                    context.duration = 0.3
                    context.allowsImplicitAnimation = true
                    clip.animator().setBoundsOrigin(origin)
                }, completionHandler: { [weak self] in
                    guard let self else { return }
                    scroll.reflectScrolledClipView(scroll.contentView)
                    flights -= 1
                    readDaysSoon()
                })
            } else {
                clip.scroll(to: origin)
                scroll.reflectScrolledClipView(clip)
            }
        }

        /// The row at the top of the pane and how far it is scrolled
        /// past, to put it back after a reload: rows arriving above it
        /// (a sync into a past day) then do not move what is on screen.
        private func topRow() -> (key: String, past: CGFloat)? {
            let top = scroll.contentView.bounds.minY + scroll.contentInsets.top
            let row = table.row(at: NSPoint(x: 1, y: top + 1))
            guard row >= 0, row < lines.count else { return nil }
            return (lines[row].key, top - table.rect(ofRow: row).minY)
        }

        private func restore(_ held: (key: String, past: CGFloat)) {
            guard let row = lines.firstIndex(where: { $0.key == held.key }) else { return }
            scrollTo(y: table.rect(ofRow: row).minY + held.past - scroll.contentInsets.top, animated: false)
        }
    }

    /// A day's header: a group row. The label is not the cell's
    /// `textField`: the table restyles that one itself, and not for
    /// every header at once (new ones came in small, and a selection
    /// made the ones on screen larger). The font (12 pt semibold, the
    /// sidebar's workspace heading) and the colour are set here, once. A line runs under it,
    /// the rows' divider (`NSColor.borderSubtle`), across the cell.
    private final class HeaderCell: NSTableCellView {
        static let identifier = NSUserInterfaceItemIdentifier("AgendaHeader")

        let label = NSTextField(labelWithString: "")
        /// The day's Add, right after the label (the web's
        /// `.upcoming-day-add`). It keeps its place while unseen, so a
        /// long heading is cut the same hovered or not.
        private let add = AddButton()
        private var onAdd: (() -> Void)?

        init() {
            super.init(frame: .zero)
            identifier = Self.identifier
            label.font = .systemFont(ofSize: 12, weight: .semibold)
            label.textColor = .textPrimary
            label.lineBreakMode = .byTruncatingTail
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
            add.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
            add.imagePosition = .imageOnly
            add.isBordered = false
            add.contentTintColor = .textSecondary
            add.refusesFirstResponder = true
            add.target = self
            add.action = #selector(addPressed(_:))
            add.isHidden = true
            add.translatesAutoresizingMaskIntoConstraints = false
            addSubview(add)
            let divider = Divider()
            divider.translatesAutoresizingMaskIntoConstraints = false
            addSubview(divider)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: leadingAnchor),
                label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
                add.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 4),
                add.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
                add.centerYAnchor.constraint(equalTo: label.centerYAnchor),
                add.widthAnchor.constraint(equalToConstant: AddButton.side),
                add.heightAnchor.constraint(equalToConstant: AddButton.side),
                divider.leadingAnchor.constraint(equalTo: leadingAnchor),
                divider.trailingAnchor.constraint(equalTo: trailingAnchor),
                divider.bottomAnchor.constraint(equalTo: bottomAnchor),
                divider.heightAnchor.constraint(equalToConstant: 1),
            ])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not built from a nib") }

        /// The day's "+": `title` names it (nil and the day has none),
        /// `visible` whether it is drawn now, `lit` whether the pointer
        /// is on it.
        func show(add title: String?, visible: Bool, lit: Bool, run: @escaping () -> Void) {
            add.isHidden = title == nil
            add.alphaValue = visible ? 1 : 0
            add.lit = lit
            add.toolTip = title
            add.setAccessibilityLabel(title)
            onAdd = run
        }

        @objc private func addPressed(_ sender: Any?) { onAdd?() }

        /// Whether `point`, in the cell's coordinates, is on the "+".
        func addContains(_ point: NSPoint) -> Bool {
            !add.isHidden && add.frame.insetBy(dx: -2, dy: -2).contains(point)
        }

        /// The "+", with a rounded ground behind it while the pointer
        /// is on it: the sign that a click here adds. Drawn, not a
        /// layer's colour, so it follows the appearance.
        private final class AddButton: NSButton {
            var lit = false {
                didSet { if lit != oldValue { needsDisplay = true } }
            }

            /// Its width and its height. As tall as it was drawn when
            /// the constraints said 16: they size the alignment rect,
            /// and a borderless button's is 1.5 pt inside its frame at
            /// the top and the bottom, so the ground came out 16 by 19.
            static let side: CGFloat = 19

            /// None, so the constraints size the frame, the square the
            /// ground fills.
            override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

            override func draw(_ dirtyRect: NSRect) {
                if lit {
                    PaneColor.shade(.load()).setFill()
                    NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill()
                }
                super.draw(dirtyRect)
            }
        }

        /// The line, drawn rather than a layer's colour so it follows
        /// the appearance (light, dark) on its own.
        private final class Divider: NSView {
            override func draw(_ dirtyRect: NSRect) {
                PaneColor.rule(.load()).setFill()
                bounds.fill(using: .sourceOver)
            }
        }
    }

    /// A row that draws its own selection in the inset style's rounded
    /// shape: `selection` while the table has the keys in the key
    /// window, `selection_dormant` once it does not (the keyboard in
    /// the item panel, or another window key), as a list's rows. It
    /// never reports itself emphasized, so its cells are not told to
    /// draw as on the accent colour.
    /// The context-menu outline over a row: 2 pt of `accent` inside
    /// its frame, rounded as the selection is, over a wash of
    /// `selection` at a tenth (the web's). Takes no clicks.
    private final class MenuOutline: NSView {
        var radius: CGFloat = 6

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func draw(_ dirtyRect: NSRect) {
            if let context = NSGraphicsContext.current {
                context.saveGraphicsState()
                context.cgContext.setAlpha(DndListView.menuWashTint)
                NSColor.selection.setFill()
                NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
                context.restoreGraphicsState()
            }
            let width: CGFloat = 2
            let rect = bounds.insetBy(dx: width / 2, dy: width / 2)
            let r = max(0, radius - width / 2)
            let path = NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r)
            path.lineWidth = width
            NSColor.accent.setStroke()
            path.stroke()
        }
    }

    private final class RowView: NSTableRowView, TintedView {
        static let identifier = NSUserInterfaceItemIdentifier("AgendaRowView")
        /// The selection's margin either side, and its corners.
        static let inset: CGFloat = 10
        static let radius: CGFloat = 6

        /// The row's place in the day a dragged row would land on.
        struct Drop: Equatable {
            /// The section's first line (its header), and its last.
            let first: Bool
            let last: Bool
        }

        /// Set while a drag is over the row's day: the row has the
        /// day's tint and its part of the day's outline (the web's
        /// `.upcoming-day[data-drop-target]`).
        var drop: Drop? {
            didSet { if drop != oldValue { needsDisplay = true } }
        }

        /// Whether the rows either side are selected too: a run of
        /// selected rows is one block, rounded at its ends.
        struct Joins: Equatable {
            var above = false
            var below = false
        }

        var joins = Joins() {
            didSet { if joins != oldValue, isSelected { needsDisplay = true } }
        }

        /// The row is in the air: its content and its
        /// selection are drawn faint, the day's tint and outline not.
        var faint = false {
            didSet {
                guard faint != oldValue else { return }
                syncFaint()
                needsDisplay = true
            }
        }
        private static let faintAlpha: CGFloat = 0.4

        private func syncFaint() {
            for view in subviews where view !== outline {
                view.alphaValue = faint ? Self.faintAlpha : 1
            }
        }

        /// A cell comes with whatever its last row left on it.
        override func didAddSubview(_ subview: NSView) {
            super.didAddSubview(subview)
            if subview !== outline { subview.alphaValue = faint ? Self.faintAlpha : 1 }
        }

        /// A context menu is open for the row. Outside the selection
        /// it is outlined in `accent`, in the selection's shape over
        /// its content; selected, the menu is the selection's, which
        /// stays live (`selection`) instead, whoever has the keys.
        var menuTarget = false {
            didSet {
                guard menuTarget != oldValue else { return }
                syncOutline()
                needsDisplay = true
            }
        }

        private func syncOutline() {
            outline.isHidden = !(menuTarget && !isSelected)
            needsLayout = true
        }
        private let outline = MenuOutline()

        override func layout() {
            super.layout()
            outline.frame = bounds.insetBy(dx: Self.inset, dy: 0)
            // Over the cells, which the table adds after the row view
            // is made.
            if subviews.last !== outline { addSubview(outline, positioned: .above, relativeTo: nil) }
        }

        init() {
            super.init(frame: .zero)
            identifier = Self.identifier
            outline.isHidden = true
            outline.radius = Self.radius
            addSubview(outline)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not built from a nib") }

        /// What the table says of the row's emphasis: it has the keys.
        private var live = false

        override var isEmphasized: Bool {
            get { false }
            set {
                guard newValue != live else { return }
                live = newValue
                needsDisplay = true
            }
        }

        /// The row's content takes the inks that read on the blue
        /// while the row is selected, in the key window or not: the
        /// dormant fill is a blue too (`selection_dormant`).
        override var isSelected: Bool {
            didSet {
                syncAppearance()
                syncOutline()
            }
        }

        func tintChanged() { syncAppearance() }

        private func syncAppearance() {
            let wanted = superview.flatMap {
                isSelected ? NSAppearance.onSelection(dark: $0.effectiveAppearance.isDark) : nil
            }
            if appearance != wanted { appearance = wanted }
        }

        override func drawSelection(in dirtyRect: NSRect) {
            let fill = live || menuTarget ? NSColor.selection : NSColor.selectionDormant
            (faint ? fill.withAlphaComponent(Self.faintAlpha) : fill).setFill()
            let rect = bounds.insetBy(dx: Self.inset, dy: 0)
            // The fill alone, no outline, as the lists' rows
            // (`DndListView.applyTokens`).
            let r = min(Self.radius, rect.height / 2)
            block(rect, first: joins.above ? 0 : r, last: joins.below ? 0 : r).fill()
        }

        /// `rect` with its upper corners rounded by `first` and its
        /// lower ones by `last`.
        private func block(_ rect: NSRect, first: CGFloat, last: CGFloat) -> NSBezierPath {
            // `top` is the radius at `minY`: the row's top edge in a
            // flipped view, its bottom edge otherwise.
            let top = isFlipped ? first : last
            let bottom = isFlipped ? last : first
            let path = NSBezierPath()
            path.move(to: NSPoint(x: rect.minX + top, y: rect.minY))
            path.line(to: NSPoint(x: rect.maxX - top, y: rect.minY))
            path.appendArc(
                from: NSPoint(x: rect.maxX, y: rect.minY), to: NSPoint(x: rect.maxX, y: rect.minY + top), radius: top)
            path.line(to: NSPoint(x: rect.maxX, y: rect.maxY - bottom))
            path.appendArc(
                from: NSPoint(x: rect.maxX, y: rect.maxY), to: NSPoint(x: rect.maxX - bottom, y: rect.maxY),
                radius: bottom)
            path.line(to: NSPoint(x: rect.minX + bottom, y: rect.maxY))
            path.appendArc(
                from: NSPoint(x: rect.minX, y: rect.maxY), to: NSPoint(x: rect.minX, y: rect.maxY - bottom),
                radius: bottom)
            path.line(to: NSPoint(x: rect.minX, y: rect.minY + top))
            path.appendArc(
                from: NSPoint(x: rect.minX, y: rect.minY), to: NSPoint(x: rect.minX + top, y: rect.minY), radius: top)
            path.close()
            return path
        }

        /// The drop day's tint, under the selection: square where the
        /// row meets the next of its day, round at the section's ends.
        override func drawBackground(in dirtyRect: NSRect) {
            super.drawBackground(in: dirtyRect)
            guard let drop else { return }
            let rect = bounds.insetBy(dx: Self.inset, dy: 0)
            let r = min(Self.radius, rect.height / 2)
            let path = block(rect, first: drop.first ? r : 0, last: drop.last ? r : 0)
            PaneColor.shade(.load()).setFill()
            path.fill()
        }

        /// The day's outline, in `accent` (the web's, 2026-12-24),
        /// after the background and the selection so that neither
        /// covers it: a picked-up row is a selected one. Each row draws
        /// its sides, and the section's ends their rounded edge: one
        /// rounded rectangle, run past the row's bounds on the edges
        /// it shares with a neighbour of its day, so only the sides
        /// show there.
        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard let drop else { return }
            let rect = bounds.insetBy(dx: Self.inset, dy: 0)
            let r = min(Self.radius, rect.height / 2)
            let width: CGFloat = 1.5
            let past = r + width
            let topEnd = isFlipped ? drop.first : drop.last
            let bottomEnd = isFlipped ? drop.last : drop.first
            var ring = rect.insetBy(dx: width / 2, dy: 0)
            ring.origin.y += topEnd ? width / 2 : -past
            ring.size.height -= (topEnd ? width / 2 : -past) + (bottomEnd ? width / 2 : -past)
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: bounds).addClip()
            let stroke = NSBezierPath(roundedRect: ring, xRadius: r, yRadius: r)
            stroke.lineWidth = width
            NSColor.accent.setStroke()
            stroke.stroke()
            NSGraphicsContext.restoreGraphicsState()
        }

        /// The selection is drawn again when the window gains or
        /// loses key.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            syncAppearance()
            guard let window else { return }
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                center.addObserver(self, selector: #selector(keyChanged(_:)), name: name, object: window)
            }
        }

        @objc private func keyChanged(_ notification: Notification) {
            syncAppearance()
            if isSelected { needsDisplay = true }
        }

        deinit { NotificationCenter.default.removeObserver(self) }
    }

    /// The cell of the row a day's "+" opened. The row runs
    /// `PanelBox.inset` past the cell either side, its own margin
    /// (`ItemAddRow.edge`) allowing for it, so its pill stands where the
    /// rows' ticks do.
    private final class DraftCell: NSTableCellView {
        private weak var row: NSView?

        func hold(_ row: NSView) {
            self.row = row
            addSubview(row)
            needsLayout = true
        }

        override func layout() {
            super.layout()
            row?.frame = bounds.insetBy(dx: -PanelBox.inset, dy: 0)
        }
    }

    /// A row's SwiftUI content, hosted. The selection's ground is a
    /// soft grey (`RowView`), so the content is drawn the same on it.
    private final class HostCell: NSTableCellView {
        static let identifier = NSUserInterfaceItemIdentifier("AgendaRow")

        private let host = NSHostingView(rootView: AnyView(EmptyView()))
        private var content = AnyView(EmptyView())
        private var divided = false

        init() {
            super.init(frame: .zero)
            identifier = Self.identifier
            // The cell sizes the host, not the other way round.
            host.sizingOptions = []
            host.frame = bounds
            host.autoresizingMask = [.width, .height]
            addSubview(host)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not built from a nib") }

        func show(_ content: AnyView, divided: Bool) {
            self.content = content
            self.divided = divided
            draw()
        }

        private func draw() {
            let divided = divided
            host.rootView = AnyView(content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .bottom) {
                    if divided {
                        Rectangle()
                            .fill(Color(nsColor: PaneColor.rule(.load())))
                            .frame(height: 1)
                    }
                })
        }
    }
}
