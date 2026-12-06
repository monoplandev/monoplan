// The item page's subtasks (spec/subtasks.md): text nodes with done /
// not done, owned by the item. The Mac panel's field
// (`MonoplanMac/SubtasksField.swift`) for touch: a column of rows, each
// a checkbox and a text field edited in place, over a trailing "Add
// subtask" field that keeps the keyboard after Return so a list can be
// typed straight down. A field wraps, so a long subtask takes as many
// lines as it needs, with the checkbox and the grip on its first line;
// the text itself stays one line (Return commits, a pasted newline
// becomes a space).
//
// Return commits and moves down. A Backspace in an emptied row removes
// it, the caret going to the row above (the only row: the keyboard goes
// away, and the page's "Subtask" pill is back). The software keyboard
// does not report a Backspace in an empty field, so an emptied row
// holds one zero-width space (`subtaskSentinel`) for it to delete. A
// row emptied and then left is removed too. The add field holds the
// sentinel while the caret is in it and nothing is typed: a Backspace
// there goes up to the last row, or with no rows puts the keyboard away
// (the pill again). A hardware keyboard's
// Up / Down walk the rows, a wrapped row's lines first, Option+Up /
// Option+Down reorder.
//
// The grip at a row's end reorders, always shown as there is no
// pointer to hover: the row follows the finger, the rows it passes step
// aside, and the release is one move. Plain offsets over rows measured
// as they lay out.

import MonoplanCore
import SwiftUI
import UIKit

struct ItemSubtasksField: View {
    let subtasks: [Subtask]
    /// A binned item's: shown, not edited.
    var locked = false
    /// Open with the caret in the add field, once: the "Subtask" pill
    /// was tapped, on the page or on the capture that became this item.
    var startAdding: Binding<Bool> = .constant(false)
    /// Whether the caret is in any of the field's rows, for the page:
    /// a field opened by the "Subtask" pill and left empty goes again.
    var active: Binding<Bool> = .constant(false)
    let add: (String) -> Void
    /// A subtask's id and its new text, trimmed and not empty.
    let setText: (String, String) -> Void
    let setDone: (String, Bool) -> Void
    /// Move the subtask so it ends at the index.
    let move: (String, Int) -> Void
    let remove: (String) -> Void

    enum Focus: Hashable {
        case row(String)
        case add
    }

    /// A grip drag in flight: the row that was at `from` is `dy` points
    /// off its slot and would land at `to`.
    private struct Drag: Equatable {
        let id: String
        let from: Int
        var to: Int
        var dy: CGFloat
    }

    /// An order just asked for, shown until the reread brings it: a
    /// write comes back a moment later, and without this the rows would
    /// jump back to the old order and then to the new. It holds only
    /// while the engine's order is still the one it was made over.
    private struct Pending {
        let base: [String]
        let order: [String]
    }

    /// One line's row: a full-height touch target, growing with the
    /// text (Dynamic Type). A wrapped row is taller.
    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 44

    @FocusState private var focus: Focus?
    @State private var drag: Drag?
    @State private var pending: Pending?
    @State private var addDraft = ""
    @State private var addSelection: TextSelection?
    @State private var addFieldHeight: CGFloat = 0
    /// Each row's laid-out height, by subtask id.
    @State private var heights: [String: CGFloat] = [:]

    private var shown: [Subtask] {
        guard let pending, pending.base == subtasks.map(\.id) else { return subtasks }
        let byId = Dictionary(subtasks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return pending.order.compactMap { byId[$0] }
    }

    var body: some View {
        let rows = shown
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, sub in
                SubtaskRow(
                    sub: sub, focus: $focus, locked: locked, height: rowHeight, linePad: linePad,
                    dragged: drag?.id == sub.id,
                    commit: { setText(sub.id, $0) },
                    toggle: { setDone(sub.id, $0) },
                    step: { focusAt(index + $0, rows) },
                    shift: {
                        let to = index + $0
                        if rows.indices.contains(to) { reorder(sub.id, to: to, rows) }
                    },
                    removeRow: { remove(sub.id) },
                    removeAndStepUp: {
                        // The row above takes the caret; the add field
                        // when it was the first, and nothing when it
                        // was the only one.
                        focus = index > 0 ? .row(rows[index - 1].id) : rows.count > 1 ? .add : nil
                        remove(sub.id)
                    },
                    gripMoved: { delta in
                        if drag?.id != sub.id { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
                        let from = drag?.id == sub.id ? drag?.from ?? index : index
                        let target = Self.dragTarget(from: from, delta: delta, heights: rowHeights(rows))
                        drag = Drag(id: sub.id, from: from, to: target.to, dy: target.dy)
                    },
                    gripReleased: { drop(rows) }
                )
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heights[sub.id] = $0 }
                .offset(y: shift(of: sub.id, at: index))
                .zIndex(drag?.id == sub.id ? 1 : 0)
                // The rows stepping aside ease; the dragged one tracks
                // the finger, and nothing eases as it lands.
                .animation(
                    drag == nil || drag?.id == sub.id ? nil : .easeOut(duration: 0.12), value: drag?.to)
            }
            if !locked {
                addRow(rows)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Subtasks"))
        .onAppear {
            guard startAdding.wrappedValue, !locked else { return }
            startAdding.wrappedValue = false
            focus = .add
        }
        .onChange(of: focus) { active.wrappedValue = focus != nil }
    }

    private func addRow(_ rows: [Subtask]) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "plus")
                .foregroundStyle(.tertiary)
                .frame(width: 24, height: rowHeight)
            TextField("Subtask", text: $addDraft, selection: $addSelection, axis: .vertical)
                .accessibilityLabel("Add subtask")
                .focused($focus, equals: .add)
                .submitLabel(.next)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { addFieldHeight = $0 }
                // The sentinel hides the field's own placeholder.
                .overlay(alignment: .topLeading) {
                    if addDraft == subtaskSentinel {
                        Text("Subtask")
                            .foregroundStyle(.placeholder)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.vertical, linePad)
                // Return adds and keeps the keyboard for the next one;
                // on an empty field it puts the keyboard away.
                .onSubmit(submitAdd)
                .onKeyPress(.return) {
                    submitAdd()
                    return .handled
                }
                .onChange(of: addDraft) { old, new in
                    if let text = subtaskOneLineEdit(old: old, new: new, submit: submitAdd) {
                        addDraft = text
                    } else if new.isEmpty, focus == .add {
                        if old == subtaskSentinel {
                            // The Backspace that deleted the sentinel:
                            // up to the last row, or away.
                            focus = rows.last.map { .row($0.id) }
                        } else {
                            holdSentinel()
                        }
                    }
                }
                .onKeyPress(keys: [.delete, .upArrow], phases: .down) { press in
                    guard let last = rows.last else { return .ignored }
                    let leave =
                        press.key == .delete
                        ? addTyped.isEmpty
                        : !press.modifiers.contains(.option)
                            && subtaskCaretAtEdge(
                                up: true, text: addDraft, selection: addSelection,
                                wrapped: addFieldHeight > lineHeight * 1.5)
                    guard leave else { return .ignored }
                    focus = .row(last.id)
                    return .handled
                }
                .onChange(of: focus) {
                    if focus == .add {
                        if addDraft.isEmpty { holdSentinel() }
                    } else {
                        commitAdd()
                        // Out of the field: its own placeholder again.
                        if addTyped.isEmpty { addDraft = "" }
                    }
                }
        }
        .frame(minHeight: rowHeight)
    }

    /// The body text's line, and the padding that centres one line in a
    /// row.
    private var lineHeight: CGFloat { UIFont.preferredFont(forTextStyle: .body).lineHeight }
    private var linePad: CGFloat { max(0, (rowHeight - lineHeight) / 2) }

    /// What has been typed in the add field: its draft without the
    /// sentinel.
    private var addTyped: String { addDraft.replacingOccurrences(of: subtaskSentinel, with: "") }

    /// The empty add field, with the caret in it, takes the sentinel
    /// for a Backspace to delete.
    private func holdSentinel() {
        addDraft = subtaskSentinel
        addSelection = TextSelection(insertionPoint: addDraft.endIndex)
    }

    private func submitAdd() {
        guard commitAdd() else {
            focus = nil
            return
        }
        focus = .add
    }

    @discardableResult
    private func commitAdd() -> Bool {
        let text = addTyped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        addDraft = ""
        add(text)
        return true
    }

    /// Focus the row at `index`, or the add field past the end.
    private func focusAt(_ index: Int, _ rows: [Subtask]) {
        if rows.indices.contains(index) {
            focus = .row(rows[index].id)
        } else if index >= rows.count, !locked {
            focus = .add
        }
    }

    private func reorder(_ id: String, to: Int, _ rows: [Subtask]) {
        var order = rows.map(\.id)
        order.removeAll { $0 == id }
        order.insert(id, at: min(to, order.count))
        pending = Pending(base: subtasks.map(\.id), order: order)
        move(id, to)
    }

    private func drop(_ rows: [Subtask]) {
        guard let landed = drag else { return }
        var still = Transaction()
        still.disablesAnimations = true
        withTransaction(still) {
            drag = nil
            // The list changing under the drag (another device) voids it.
            if landed.to != landed.from, rows.indices.contains(landed.from), rows[landed.from].id == landed.id {
                reorder(landed.id, to: landed.to, rows)
            }
        }
    }

    private func rowHeights(_ rows: [Subtask]) -> [CGFloat] {
        rows.map { heights[$0.id] ?? rowHeight }
    }

    /// How far the row at `index` is drawn from its slot: the dragged
    /// one by the finger, those between its slot and its target by the
    /// dragged row's height towards the slot it left.
    private func shift(of id: String, at index: Int) -> CGFloat {
        guard let drag else { return 0 }
        if drag.id == id { return drag.dy }
        let h = heights[drag.id] ?? rowHeight
        if index > drag.from, index <= drag.to { return -h }
        if index < drag.from, index >= drag.to { return h }
        return 0
    }

    /// Where a grip drag stands: the row that started at `from`, of rows
    /// `heights` tall, with the finger `delta` points from where it went
    /// down. `dy` is the row's offset, held inside the list; `to` the
    /// index it would land at, changing as it crosses half of the next
    /// row over. The web's `dragTarget`.
    static func dragTarget(from: Int, delta: CGFloat, heights: [CGFloat]) -> (dy: CGFloat, to: Int) {
        let count = heights.count
        guard count > 0, heights.indices.contains(from), heights.allSatisfy({ $0 > 0 }) else { return (0, from) }
        func sum(_ a: Int, _ b: Int) -> CGFloat { a < b ? heights[a..<b].reduce(0, +) : 0 }
        let dy = min(max(delta, -sum(0, from)), sum(from + 1, count))
        var to = from
        if dy > 0 {
            while to + 1 < count, dy >= sum(from + 1, to + 1) + heights[to + 1] / 2 { to += 1 }
        } else {
            while to > 0, -dy >= sum(to, from) + heights[to - 1] / 2 { to -= 1 }
        }
        return (dy, to)
    }
}

/// A field's text after an edit, when it must change: a subtask is one
/// line. A newline typed on its own is a Return (`submit`, and the text
/// as it was); any other (a paste) becomes a space. Nil leaves it.
private func subtaskOneLineEdit(old: String, new: String, submit: () -> Void) -> String? {
    guard new.contains(where: \.isNewline) else { return nil }
    if new.filter({ !$0.isNewline }) == old, new.count == old.count + 1 {
        submit()
        return old
    }
    return String(new.map { $0.isNewline ? " " : $0 })
}

/// What an emptied row's field holds, so the software keyboard has a
/// character to delete and the Backspace that does it can be seen: a
/// zero-width space. Never part of a subtask's text.
private let subtaskSentinel = "\u{200B}"

/// Whether a hardware keyboard's Up / Down should leave a field for the
/// row beside it: a field of one visual line always does, a wrapped one
/// only from the very start (Up) or end (Down) of its text, so the
/// arrows walk its lines first. The web's `atEdge`.
private func subtaskCaretAtEdge(up: Bool, text: String, selection: TextSelection?, wrapped: Bool) -> Bool {
    guard wrapped else { return true }
    guard let selection else { return true }
    guard case .selection(let range) = selection.indices, range.isEmpty else { return false }
    return up ? range.lowerBound == text.startIndex : range.upperBound == text.endIndex
}

/// One subtask: its checkbox, its text edited in place, and the grip
/// that drags it.
private struct SubtaskRow: View {
    let sub: Subtask
    var focus: FocusState<ItemSubtasksField.Focus?>.Binding
    let locked: Bool
    /// One line's height, and the padding that centres a line in it.
    let height: CGFloat
    let linePad: CGFloat
    /// This row is the one being dragged.
    let dragged: Bool
    let commit: (String) -> Void
    let toggle: (Bool) -> Void
    /// Move the caret a row up (-1) or down (1).
    let step: (Int) -> Void
    /// Move this row up (-1) or down (1).
    let shift: (Int) -> Void
    /// Remove this row; and the same with the caret going to the row
    /// above, for a Backspace that has it.
    let removeRow: () -> Void
    let removeAndStepUp: () -> Void
    /// The grip dragged this far down from where it was pressed.
    let gripMoved: (CGFloat) -> Void
    let gripReleased: () -> Void
    @State private var draft: String
    @State private var selection: TextSelection?
    @State private var fieldHeight: CGFloat = 0
    /// A Backspace has removed this row: the focus leaving it is not a
    /// second removal.
    @State private var removed = false

    init(
        sub: Subtask, focus: FocusState<ItemSubtasksField.Focus?>.Binding, locked: Bool, height: CGFloat,
        linePad: CGFloat, dragged: Bool,
        commit: @escaping (String) -> Void, toggle: @escaping (Bool) -> Void,
        step: @escaping (Int) -> Void, shift: @escaping (Int) -> Void,
        removeRow: @escaping () -> Void, removeAndStepUp: @escaping () -> Void,
        gripMoved: @escaping (CGFloat) -> Void, gripReleased: @escaping () -> Void
    ) {
        self.sub = sub
        self.focus = focus
        self.locked = locked
        self.height = height
        self.linePad = linePad
        self.dragged = dragged
        self.commit = commit
        self.toggle = toggle
        self.step = step
        self.shift = shift
        self.removeRow = removeRow
        self.removeAndStepUp = removeAndStepUp
        self.gripMoved = gripMoved
        self.gripReleased = gripReleased
        _draft = State(initialValue: sub.text)
    }

    private var focused: Bool { focus.wrappedValue == .row(sub.id) }
    /// What has been typed: the draft without the sentinel.
    private var typed: String { draft.replacingOccurrences(of: subtaskSentinel, with: "") }
    private var ink: HierarchicalShapeStyle { sub.done && !focused ? .secondary : .primary }

    var body: some View {
        // Top: the checkbox and the grip are one line tall, on a wrapped
        // row's first line.
        HStack(alignment: .top, spacing: 12) {
            if locked {
                ItemCheckbox(state: sub.done ? .done : .backlog)
                    .frame(width: 24, height: height)
                Text(sub.text)
                    .foregroundStyle(ink)
                    .strikethrough(sub.done)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, linePad)
            } else {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    toggle(!sub.done)
                } label: {
                    ItemCheckbox(state: sub.done ? .done : .backlog)
                        .padding(10)
                        .contentShape(Rectangle())
                        .padding(-10)
                }
                .buttonStyle(.plain)
                .frame(width: 24, height: height)
                .accessibilityLabel(sub.done ? String(localized: "Mark not done") : String(localized: "Mark done"))
                field
                grip
            }
        }
        .frame(maxWidth: .infinity, minHeight: height, alignment: .leading)
        // Lifted off the page while it is dragged.
        .opacity(dragged ? 0.7 : 1)
    }

    private var field: some View {
        TextField("Subtask", text: $draft, selection: $selection, axis: .vertical)
            .foregroundStyle(ink)
            .strikethrough(sub.done && !focused)
            .focused(focus, equals: .row(sub.id))
            .submitLabel(.next)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fieldHeight = $0 }
            // The sentinel hides the field's own placeholder.
            .overlay(alignment: .topLeading) {
                if !draft.isEmpty, typed.isEmpty {
                    Text("Subtask")
                        .foregroundStyle(.placeholder)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .padding(.vertical, linePad)
            // The focus leaving is the commit.
            .onSubmit { step(1) }
            .onKeyPress(.return) {
                step(1)
                return .handled
            }
            .onChange(of: draft) { old, new in
                if let text = subtaskOneLineEdit(old: old, new: new, submit: { step(1) }) {
                    draft = text
                } else if new.isEmpty, focused {
                    if old == subtaskSentinel {
                        // The Backspace that deleted the sentinel.
                        removed = true
                        removeAndStepUp()
                    } else {
                        // Emptied: the next Backspace has the sentinel
                        // to delete.
                        draft = subtaskSentinel
                        selection = TextSelection(insertionPoint: draft.endIndex)
                    }
                }
            }
            .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                let delta = press.key == .upArrow ? -1 : 1
                if press.modifiers.contains(.option) {
                    shift(delta)
                } else if subtaskCaretAtEdge(
                    up: delta < 0, text: draft, selection: selection,
                    wrapped: fieldHeight > (height - 2 * linePad) * 1.5)
                {
                    step(delta)
                } else {
                    return .ignored
                }
                return .handled
            }
            // A hardware keyboard's Backspace, on a fresh press only: a
            // held one empties this row and stops.
            .onKeyPress(.delete, phases: .down) { _ in
                guard typed.isEmpty else { return .ignored }
                removed = true
                removeAndStepUp()
                return .handled
            }
            .onChange(of: focused) { if !focused { finish() } }
            // Changed elsewhere (another device): shown, unless this
            // one is being typed in.
            .onChange(of: sub.text) { if !focused { draft = sub.text } }
    }

    private var grip: some View {
        Image(systemName: "line.3.horizontal")
            .foregroundStyle(.tertiary)
            .frame(width: 36, height: height)
            .contentShape(Rectangle())
            // From the touch itself, and ahead of the page's scroll
            // and the sheet's pull: a drag that starts on the grip is
            // the row's. Global: the row moves with the drag, so its
            // own space would feed the offset back in.
            .highPriorityGesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .onChanged { gripMoved($0.translation.height) }
                    .onEnded { _ in gripReleased() }
            )
            .accessibilityHidden(true)
    }

    /// The row left: its text kept when it changed, and the row itself
    /// removed when it was emptied.
    private func finish() {
        guard !removed else { return }
        let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            removeRow()
        } else if trimmed != sub.text {
            draft = trimmed
            commit(trimmed)
        } else {
            draft = sub.text
        }
    }
}
