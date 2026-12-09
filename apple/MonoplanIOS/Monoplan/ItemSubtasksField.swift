// The item page's subtasks (spec/subtasks.md): text nodes with done /
// not done, owned by the item. The Mac panel's field
// (`MonoplanMac/SubtasksField.swift`) for touch: a column of rows, each
// a checkbox and a text field edited in place. The row the caret is in
// has a faint grey fill behind it. A done subtask is greyed, not
// struck through. There is no standing "Add subtask" row: the add
// field shows as "+ Subtask" only while there are no subtasks, nothing
// is typed in it and the caret is elsewhere; after that a new subtask is started by
// Return at the end of the list (Return in the last row, or in the add
// field itself, which keeps the keyboard so a list can be typed
// straight down), the add field then looking like one more row, and
// going again when the caret leaves it. A subtask sent is drawn as a
// row at once, ahead of the write and the reread that bring the
// engine's own (`sending`). The add field's box can be ticked while its
// text is being typed: the subtask is added already done, in the one
// write, and the keyboard stays for the next; with nothing typed the
// box does nothing. A field wraps, so a long subtask takes as many
// lines as it needs, with the checkbox and the grip on its first line;
// the text itself stays one line (Return commits, a pasted newline
// becomes a space).
//
// Return commits and moves down. A Backspace in an emptied row removes
// it, the caret going to the row above (the only row: the keyboard goes
// away, and the page's "Subtask" pill is back), after its last
// character. The software keyboard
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
    /// Add a subtask at the end, already ticked if the second argument
    /// says so (the add row's box). The third is called once the
    /// subtask is among `subtasks`, or the write has failed: until then
    /// the field shows the text as a row of its own (`sending`).
    let add: (String, Bool, @escaping () -> Void) -> Void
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

    private struct Sending: Identifiable {
        let id = UUID()
        let text: String
        let done: Bool
    }

    /// One line's row: a full-height touch target, growing with the
    /// text (Dynamic Type). A wrapped row is taller.
    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 44

    @FocusState private var focus: Focus?
    @State private var drag: Drag?
    @State private var pending: Pending?
    /// The row a Backspace is sending the caret up to: it takes the
    /// caret at the end of its text, where the deleting left off.
    @State private var caretToEnd: String?
    /// Subtasks sent and not yet read back, oldest first: drawn as
    /// rows after the engine's at once, so Return is not a wait on the
    /// write and the reread.
    @State private var sending: [Sending] = []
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
                    sub: sub, focus: $focus, caretToEnd: $caretToEnd, locked: locked, height: rowHeight, linePad: linePad,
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
                        caretToEnd = index > 0 ? rows[index - 1].id : nil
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
            // Sent, not yet read back: a row's look, nothing to tap for
            // the moment it lasts.
            ForEach(sending) { sent in
                HStack(alignment: .top, spacing: 12) {
                    ItemCheckbox(state: sent.done ? .done : .backlog)
                        .frame(width: 24, height: rowHeight)
                    Text(sent.text)
                        .foregroundStyle(sent.done ? .secondary : .primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, linePad)
                    Spacer(minLength: 0)
                    Image(systemName: "line.3.horizontal")
                        .foregroundStyle(.tertiary)
                        .frame(width: 36, height: rowHeight)
                        .accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
            }
            if !locked {
                // Always there to take the caret, but seen only as the
                // first subtask's field or while the caret is in it.
                let showsAdd = (rows.isEmpty && sending.isEmpty) || focus == .add
                addRow(rows)
                    // Not clipped: its fill reaches past the row, and
                    // unseen it is hidden by the opacity alone.
                    .frame(height: showsAdd ? nil : 0, alignment: .top)
                    .opacity(showsAdd ? 1 : 0)
                    .allowsHitTesting(showsAdd)
                    .accessibilityHidden(!showsAdd)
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
        // "+ Subtask" once only: the first subtask's field with nothing
        // typed and the caret elsewhere. With the caret in it, and
        // from then on, it is one more row, an unticked box.
        let fresh = rows.isEmpty && sending.isEmpty && addTyped.isEmpty && focus != .add
        return HStack(alignment: .top, spacing: 12) {
            Group {
                if fresh {
                    Image(systemName: "plus").foregroundStyle(.tertiary).accessibilityHidden(true)
                } else {
                    // Ticked with text typed, the subtask is added done.
                    // The box itself never shows a tick: the new row
                    // above carries it. A tap on a button leaves the
                    // caret where it is, so the field is not left (which
                    // would add the text unticked) and keeps the keyboard.
                    Button {
                        guard commitAdd(done: true) else { return }
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        focus = .add
                    } label: {
                        ItemCheckbox(state: .backlog)
                            .padding(10)
                            .contentShape(Rectangle())
                            .padding(-10)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "Add subtask as done"))
                }
            }
            .frame(width: 24, height: rowHeight)
            TextField(fresh ? "Subtask" : "", text: $addDraft, selection: $addSelection, axis: .vertical)
                .accessibilityLabel("Add subtask")
                .focused($focus, equals: .add)
                .submitLabel(.next)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { addFieldHeight = $0 }
                // The sentinel hides the field's own placeholder.
                .overlay(alignment: .topLeading) {
                    if fresh, addDraft == subtaskSentinel {
                        Text("Subtask")
                            .foregroundStyle(.placeholder)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.vertical, linePad)
                // Return adds and keeps the keyboard for the next one;
                // on an empty field it does nothing.
                .onSubmit(submitAdd)
                .onKeyPress(.return) {
                    submitAdd()
                    return .handled
                }
                .onChange(of: addDraft) { old, new in
                    if let edit = subtaskOneLineEdit(old: old, new: new) {
                        addDraft = edit.text
                        // Sent, the field starts again from nothing.
                        if edit.isReturn { submitAdd() }
                    } else if new.isEmpty, focus == .add {
                        if old == subtaskSentinel {
                            // The Backspace that deleted the sentinel:
                            // up to the end of the last row, or away.
                            caretToEnd = rows.last?.id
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
                    if press.key == .delete { caretToEnd = last.id }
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
        .background { SubtaskActiveFill(active: focus == .add) }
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

    /// Return in the add field: what is typed is added and the caret
    /// stays for the next. With nothing typed it does nothing.
    private func submitAdd() {
        commitAdd()
        focus = .add
    }

    @discardableResult
    private func commitAdd(done: Bool = false) -> Bool {
        let text = addTyped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        addDraft = ""
        // Shown at once, until the engine's own row takes its place.
        let sent = Sending(text: text, done: done)
        sending.append(sent)
        add(text, done) { sending.removeAll { $0.id == sent.id } }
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
/// line. A newline typed on its own is a Return (`isReturn`, and the
/// text as it was); any other (a paste) becomes a space. Nil leaves it.
/// The caller puts the text back first and acts on the Return second:
/// what the Return does to the field (the add field empties itself)
/// must be the last word, not undone by the text going back.
private func subtaskOneLineEdit(old: String, new: String) -> (text: String, isReturn: Bool)? {
    guard new.contains(where: \.isNewline) else { return nil }
    if new.filter({ !$0.isNewline }) == old, new.count == old.count + 1 {
        return (old, true)
    }
    return (String(new.map { $0.isNewline ? " " : $0 }), false)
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

/// The faint grey fill behind the row the caret is in: a field's box
/// (`itemField()`), reaching as far past the row as theirs do.
private struct SubtaskActiveFill: View {
    let active: Bool

    var body: some View {
        if active {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.quaternary.opacity(0.5))
                .padding(.horizontal, -itemFieldInset)
        }
    }
}

/// One subtask: its checkbox, its text edited in place, and the grip
/// that drags it.
private struct SubtaskRow: View {
    let sub: Subtask
    var focus: FocusState<ItemSubtasksField.Focus?>.Binding
    /// Set to this row's id when a Backspace sends the caret up to it.
    @Binding var caretToEnd: String?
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
        sub: Subtask, focus: FocusState<ItemSubtasksField.Focus?>.Binding, caretToEnd: Binding<String?>,
        locked: Bool, height: CGFloat,
        linePad: CGFloat, dragged: Bool,
        commit: @escaping (String) -> Void, toggle: @escaping (Bool) -> Void,
        step: @escaping (Int) -> Void, shift: @escaping (Int) -> Void,
        removeRow: @escaping () -> Void, removeAndStepUp: @escaping () -> Void,
        gripMoved: @escaping (CGFloat) -> Void, gripReleased: @escaping () -> Void
    ) {
        self.sub = sub
        self.focus = focus
        _caretToEnd = caretToEnd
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
        .background { SubtaskActiveFill(active: focused) }
        // Lifted off the page while it is dragged.
        .opacity(dragged ? 0.7 : 1)
    }

    private var field: some View {
        TextField("Subtask", text: $draft, selection: $selection, axis: .vertical)
            .foregroundStyle(ink)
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
                if let edit = subtaskOneLineEdit(old: old, new: new) {
                    draft = edit.text
                    if edit.isReturn { step(1) }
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
            .onChange(of: focused) {
                if !focused {
                    finish()
                } else if caretToEnd == sub.id {
                    caretToEnd = nil
                    putCaretAtEnd()
                }
            }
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

    /// The caret after the row's last character: where a Backspace that
    /// removed the row below goes on from. Said now and again once the
    /// field has the keyboard, which places a caret of its own as it
    /// takes it.
    private func putCaretAtEnd() {
        selection = TextSelection(insertionPoint: draft.endIndex)
        DispatchQueue.main.async {
            if focused { selection = TextSelection(insertionPoint: draft.endIndex) }
        }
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
