// The item panel's subtasks (spec/subtasks.md): text nodes with done /
// not done, owned by the item. A column of rows, each a checkbox and a
// text field, the iOS field's mechanics (`ItemSubtasksField.swift`) for
// a pointer and a keyboard. There is no standing add row: the add field
// shows as "+ Subtask" only while there are no subtasks, nothing is
// typed in it and the caret is elsewhere; after that a new subtask is started by Return at the end
// of the list (Return in the last row, or in the add field itself,
// which keeps the caret so a list can be typed straight down), the add
// field then looking like one more row, and going again when the caret
// leaves it. The row the caret is in has a faint grey fill. A done
// subtask is greyed, not struck through. The add field's box can be
// ticked while its text is being typed: the subtask is added already
// done, in the one write, and the caret stays for the next; with
// nothing typed the box does nothing. Nothing waits on the engine
// to be seen: a subtask sent is drawn as a row at once, a removed row
// goes at once and a tick shows at once, each until the reread that
// brings the engine's own (`sending`, `removing`, `ticks`). A field wraps, so a long
// subtask takes as many lines as it needs, with the checkbox and the
// grip on its first line; the text itself stays one line (Return
// commits, a pasted newline becomes a space).
//
// Return commits and moves down. Backspace in an emptied row removes
// it, the caret going to the row above after its last character (the
// only row: to the add field, "+ Subtask" again); a row emptied and
// then left is removed too. Up / Down walk the rows (within a wrapped
// row they walk its lines first), Option+Up / Option+Down reorder,
// Escape puts the text back.
//
// The pointer reorders by the grip at a row's end: the row follows the
// pointer, the rows it passes step aside, and the release is one move.
// Plain SwiftUI offsets over rows measured as they lay out, no table and
// no system drag session (spec/mac-dnd-plan.md is about the item lists).

import AppKit
import MonoplanCore
import SwiftUI

struct SubtasksField: View {
    let subtasks: [Subtask]
    /// A binned item's: shown, not edited.
    var locked = false
    /// The text, and whether it is added already ticked (the add
    /// row's box).
    let add: (String, Bool) -> Void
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

    /// A subtask sent and not yet read back: drawn as a row after the
    /// engine's until one that was not there when it was sent (`base`)
    /// has its text.
    private struct Sending: Identifiable {
        let id = UUID()
        let text: String
        let done: Bool
        let base: Set<String>
    }

    /// How long a row is drawn ahead of the engine before it is given
    /// up on: a write that failed says so elsewhere (the window's
    /// error), and the field goes back to what the engine holds.
    private static let patience: TimeInterval = 5

    /// One line's row. A wrapped row is taller; the text's line is 16.
    static let rowHeight: CGFloat = 28
    static let linePad: CGFloat = (rowHeight - 16) / 2

    @FocusState private var focus: Focus?
    @State private var drag: Drag?
    @State private var pending: Pending?
    @State private var addDraft = ""
    @State private var sending: [Sending] = []
    /// Rows a removal is out for: not drawn, ahead of the reread.
    @State private var removing: Set<String> = []
    /// Ticks asked for, by subtask id, shown until the engine's own
    /// value is the same.
    @State private var ticks: [String: Bool] = [:]
    /// The row a Backspace is sending the caret up to: it takes the
    /// caret at the end of its text, where the deleting left off.
    @State private var caretToEnd: String?
    /// Each row's laid-out height, by subtask id.
    @State private var heights: [String: CGFloat] = [:]

    private var shown: [Subtask] {
        var rows = subtasks
        if let pending, pending.base == subtasks.map(\.id) {
            let byId = Dictionary(subtasks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            rows = pending.order.compactMap { byId[$0] }
        }
        return rows.filter { !removing.contains($0.id) }.map { sub in
            guard let done = ticks[sub.id], done != sub.done else { return sub }
            var sub = sub
            sub.done = done
            return sub
        }
    }

    /// The sent subtasks the engine's list does not hold yet, oldest
    /// first. Worked out from the list as it is drawn, so the engine's
    /// row takes a sent one's place in the same pass.
    private var unread: [Sending] {
        var claimed: Set<String> = []
        return sending.filter { sent in
            guard
                let hit = subtasks.first(where: {
                    !sent.base.contains($0.id) && !claimed.contains($0.id) && $0.text == sent.text
                })
            else { return true }
            claimed.insert(hit.id)
            return false
        }
    }

    var body: some View {
        let rows = shown
        let unread = unread
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, sub in
                SubtaskRow(
                    sub: sub, focus: $focus, caretToEnd: $caretToEnd, locked: locked,
                    dragged: drag?.id == sub.id, dragging: drag != nil,
                    commit: { setText(sub.id, $0) },
                    toggle: { done in
                        ticks[sub.id] = done
                        setDone(sub.id, done)
                        giveUp { ticks[sub.id] = nil }
                    },
                    step: { focusAt(index + $0, rows) },
                    shift: {
                        let to = index + $0
                        if rows.indices.contains(to) { reorder(sub.id, to: to, rows) }
                    },
                    removeOnly: { removeNow(sub.id) },
                    removeRow: {
                        // The row above takes the caret, after its last
                        // character; the add field when it was the
                        // first (the only one: "+ Subtask" again).
                        caretToEnd = index > 0 ? rows[index - 1].id : nil
                        if index > 0 { CaretToEnd.arm() }
                        focus = index > 0 ? .row(rows[index - 1].id) : .add
                        removeNow(sub.id)
                    },
                    gripMoved: { delta in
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
                // the pointer, and nothing eases as it lands.
                .animation(
                    drag == nil || drag?.id == sub.id ? nil : .easeOut(duration: 0.12), value: drag?.to)
            }
            // Sent, not yet read back: a row's look, nothing to press for
            // the moment it lasts.
            ForEach(unread) { sent in
                HStack(alignment: .top, spacing: 5) {
                    ItemCheckbox(state: sent.done ? .done : .backlog)
                        .frame(width: 20, height: Self.rowHeight)
                    Text(verbatim: sent.text)
                        .foregroundStyle(sent.done ? .textSecondary : .textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, Self.linePad)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    // The grip's room, so the text wraps where the
                    // row's will.
                    Color.clear.frame(width: 20, height: Self.rowHeight)
                }
                .frame(maxWidth: .infinity, minHeight: Self.rowHeight, alignment: .leading)
            }
            if !locked {
                // Always there to take the caret, but seen only as the
                // first subtask's field or while the caret is in it.
                let showsAdd = (rows.isEmpty && unread.isEmpty) || focus == .add
                addRow(rows, unsent: unread.isEmpty)
                    .frame(height: showsAdd ? nil : 0, alignment: .top)
                    .opacity(showsAdd ? 1 : 0)
                    .allowsHitTesting(showsAdd)
                    .accessibilityHidden(!showsAdd)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Subtasks"))
        // What the engine now holds needs no standing in for.
        .onChange(of: subtasks) {
            let unread = Set(unread.map(\.id))
            sending.removeAll { !unread.contains($0.id) }
            removing.formIntersection(subtasks.map(\.id))
            for sub in subtasks where ticks[sub.id] == sub.done { ticks[sub.id] = nil }
        }
    }

    /// Run `undo` once the engine has had long enough to answer: what
    /// is drawn ahead of it is given up on.
    private func giveUp(_ undo: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.patience, execute: undo)
    }

    /// Remove a row: gone at once, ahead of the write and the reread.
    private func removeNow(_ id: String) {
        removing.insert(id)
        remove(id)
        giveUp { removing.remove(id) }
    }

    private func addRow(_ rows: [Subtask], unsent: Bool) -> some View {
        // "+ Subtask" once only: the first subtask's field with nothing
        // typed and the caret elsewhere. With the caret in it, and
        // from then on, it is one more row, an unticked box.
        let fresh = rows.isEmpty && unsent && addDraft.isEmpty && focus != .add
        return HStack(alignment: .top, spacing: 5) {
            Group {
                if fresh {
                    Image(systemName: "plus").foregroundStyle(.textMuted).accessibilityHidden(true)
                } else {
                    // Ticked with text typed, the subtask is added done.
                    // The box itself never shows a tick: the new row
                    // above carries it. A click on a button does not
                    // take the focus, so the field is not left (which
                    // would add the text unticked) and keeps the caret.
                    Button {
                        commitAdd(done: true)
                        focus = .add
                    } label: {
                        ItemCheckbox(state: .backlog).contentShape(Rectangle())
                    }
                    .buttonStyle(CheckPressStyle())
                    .focusable(false)
                    .accessibilityLabel(Text("Add subtask as done"))
                }
            }
            .frame(width: 20, height: Self.rowHeight)
            // The placeholder is our own `Text`, in the ink of the
            // panel's unset "Date" and "Location" rows: a field's own
            // prompt is drawn in the system's placeholder colour.
            ZStack(alignment: .topLeading) {
                if fresh {
                    Text("Subtask")
                        .lineLimit(1)
                        .foregroundStyle(.textMuted)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                TextField("Add subtask", text: $addDraft, prompt: Text(verbatim: ""), axis: .vertical)
                    .textFieldStyle(.plain)
                    .focused($focus, equals: .add)
                    .onSubmit(submitAdd)
                    .onKeyPress(.return) {
                        submitAdd()
                        return .handled
                    }
                    .onChange(of: addDraft) { old, new in
                        if let text = oneLineEdit(old: old, new: new, submit: submitAdd) { addDraft = text }
                    }
                    .onKeyPress(keys: backspaceKeys.union([.upArrow]), phases: .down) { press in
                        guard let last = rows.last else { return .ignored }
                        let backspace = backspaceKeys.contains(press.key)
                        let leave =
                            backspace ? addDraft.isEmpty : !press.modifiers.contains(.option) && caretAtEdge(up: true)
                        guard leave else { return .ignored }
                        if backspace {
                            caretToEnd = last.id
                            CaretToEnd.arm()
                        }
                        focus = .row(last.id)
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        guard !addDraft.isEmpty else { return .ignored }
                        addDraft = ""
                        return .handled
                    }
                    .onChange(of: focus) { if focus != .add { commitAdd() } }
            }
            .padding(.vertical, Self.linePad)
        }
        .frame(minHeight: Self.rowHeight)
        .background { SubtaskActiveFill(active: focus == .add) }
    }

    private func submitAdd() {
        commitAdd()
        focus = .add
    }

    private func commitAdd(done: Bool = false) {
        let text = addDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        addDraft = ""
        // Shown at once, until the engine's own row takes its place.
        let sent = Sending(text: text, done: done, base: Set(subtasks.map(\.id)))
        sending.append(sent)
        add(text, done)
        giveUp { sending.removeAll { $0.id == sent.id } }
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
        rows.map { heights[$0.id] ?? Self.rowHeight }
    }

    /// How far the row at `index` is drawn from its slot: the dragged
    /// one by the pointer, those between its slot and its target by the
    /// dragged row's height towards the slot it left.
    private func shift(of id: String, at index: Int) -> CGFloat {
        guard let drag else { return 0 }
        if drag.id == id { return drag.dy }
        let h = heights[drag.id] ?? Self.rowHeight
        if index > drag.from, index <= drag.to { return -h }
        if index < drag.from, index >= drag.to { return h }
        return 0
    }

    /// Where a grip drag stands: the row that started at `from`, of rows
    /// `heights` tall, with the pointer `delta` points from where it went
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

/// The Backspace key as a key press reports it. The key sends U+007F,
/// which is not `KeyEquivalent.delete` (U+0008): a handler for that
/// alone never sees a Backspace (found 2026-12-09 with key events fed
/// to this field). Both, for whichever a system sends.
private let backspaceKeys: Set<KeyEquivalent> = [.delete, KeyEquivalent("\u{7F}")]

/// A field's text after an edit, when it must change: a subtask is one
/// line. A newline typed on its own is a Return (`submit`, and the text
/// as it was); any other (a paste) becomes a space. Nil leaves it.
private func oneLineEdit(old: String, new: String, submit: () -> Void) -> String? {
    guard new.contains(where: \.isNewline) else { return nil }
    if new.filter({ !$0.isNewline }) == old, new.count == old.count + 1 {
        submit()
        return old
    }
    return String(new.map { $0.isNewline ? " " : $0 })
}

/// Whether Up / Down should leave the focused field for the row beside
/// it: a field of one visual line always does, a wrapped one only from
/// the very start (Up) or end (Down) of its text, so the arrows walk its
/// lines first (AppKit takes the caret to an end on the first / last
/// line). Read off the window's field editor; without one, it leaves.
@MainActor
private func caretAtEdge(up: Bool) -> Bool {
    guard let editor = NSApp.keyWindow?.firstResponder as? NSTextView,
        let layout = editor.layoutManager
    else { return true }
    let sel = editor.selectedRange()
    if sel.length > 0 { return false }
    let glyphs = layout.numberOfGlyphs
    if glyphs == 0 { return true }
    var first = NSRange()
    layout.lineFragmentRect(forGlyphAt: 0, effectiveRange: &first)
    if NSMaxRange(first) >= glyphs { return true }
    return up ? sel.location == 0 : sel.location == (editor.string as NSString).length
}

/// The faint grey fill behind the row the caret is in, reaching a
/// little past the row each side.
private struct SubtaskActiveFill: View {
    let active: Bool

    var body: some View {
        if active {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color.paneShade)
                .padding(.horizontal, -4)
        }
    }
}

/// A Backspace is sending the caret up to the row above, to go after
/// its last character. AppKit selects a field's whole text as the field
/// takes the focus; left to a later pass that selection is drawn for a
/// frame before the caret is. So the selection is caught as it is made:
/// armed at the Backspace, this answers the field editor's select-all
/// with the caret at the end, in the same pass, and is done.
@MainActor
private enum CaretToEnd {
    private static var observer: NSObjectProtocol?
    private static var armed = 0
    private static var caught = false

    static func arm() {
        disarm()
        caught = false
        armed += 1
        let mine = armed
        observer = NotificationCenter.default.addObserver(
            forName: NSTextView.didChangeSelectionNotification, object: nil, queue: nil
        ) { note in
            MainActor.assumeIsolated {
                guard let editor = note.object as? NSTextView, editor.isFieldEditor else { return }
                let length = (editor.string as NSString).length
                // The row left is empty; the one arrived at is not.
                guard length > 0, editor.selectedRange() == NSRange(location: 0, length: length) else { return }
                // AppKit selects more than once as the field takes the
                // focus (seen with key events fed to this field): each
                // is answered, until this pass of the run loop is over.
                if !caught {
                    caught = true
                    DispatchQueue.main.async { if armed == mine { disarm() } }
                }
                editor.setSelectedRange(NSRange(location: length, length: 0))
            }
        }
        // Not for a select-all of the user's own, later.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if armed == mine { disarm() }
        }
    }

    private static func disarm() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }
}

/// The same, asked once the field has the focus: for whatever
/// `CaretToEnd` did not catch.
@MainActor
private func putCaretAtEnd() {
    DispatchQueue.main.async {
        guard let editor = NSApp.keyWindow?.firstResponder as? NSTextView else { return }
        let length = (editor.string as NSString).length
        guard editor.selectedRange().length == length else { return }
        editor.setSelectedRange(NSRange(location: length, length: 0))
    }
}

/// One subtask: its checkbox, its text edited in place, and the grip
/// that drags it, shown under the pointer.
private struct SubtaskRow: View {
    let sub: Subtask
    var focus: FocusState<SubtasksField.Focus?>.Binding
    /// Set to this row's id when a Backspace sends the caret up to it.
    @Binding var caretToEnd: String?
    let locked: Bool
    /// This row is the one being dragged; some row is.
    let dragged: Bool
    let dragging: Bool
    let commit: (String) -> Void
    let toggle: (Bool) -> Void
    /// Move the caret a row up (-1) or down (1).
    let step: (Int) -> Void
    /// Move this row up (-1) or down (1).
    let shift: (Int) -> Void
    /// Remove this row; `removeRow` the same with the caret going to
    /// the row above, for a Backspace that has it.
    let removeOnly: () -> Void
    let removeRow: () -> Void
    /// The grip dragged this far down from where it was pressed.
    let gripMoved: (CGFloat) -> Void
    let gripReleased: () -> Void
    @State private var draft: String
    @State private var hovered = false
    /// A Backspace has removed this row: the focus leaving it is not a
    /// second removal.
    @State private var removed = false

    init(
        sub: Subtask, focus: FocusState<SubtasksField.Focus?>.Binding, caretToEnd: Binding<String?>,
        locked: Bool,
        dragged: Bool, dragging: Bool,
        commit: @escaping (String) -> Void, toggle: @escaping (Bool) -> Void,
        step: @escaping (Int) -> Void, shift: @escaping (Int) -> Void,
        removeOnly: @escaping () -> Void, removeRow: @escaping () -> Void,
        gripMoved: @escaping (CGFloat) -> Void, gripReleased: @escaping () -> Void
    ) {
        self.sub = sub
        self.focus = focus
        _caretToEnd = caretToEnd
        self.locked = locked
        self.dragged = dragged
        self.dragging = dragging
        self.commit = commit
        self.toggle = toggle
        self.step = step
        self.shift = shift
        self.removeOnly = removeOnly
        self.removeRow = removeRow
        self.gripMoved = gripMoved
        self.gripReleased = gripReleased
        _draft = State(initialValue: sub.text)
    }

    /// This row's own ticks: each plays the check (`CheckMotion`).
    @State private var ticks = 0

    private var focused: Bool { focus.wrappedValue == .row(sub.id) }
    private var ink: Color { sub.done && !focused ? .textSecondary : .textPrimary }

    var body: some View {
        // Top: the checkbox and the grip are one line tall, on a wrapped
        // row's first line.
        HStack(alignment: .top, spacing: 5) {
            if locked {
                ItemCheckbox(state: sub.done ? .done : .backlog)
                    .frame(width: 20, height: SubtasksField.rowHeight)
                Text(verbatim: sub.text)
                    .foregroundStyle(ink)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, SubtasksField.linePad)
            } else {
                Button {
                    if !sub.done { ticks += 1 }
                    toggle(!sub.done)
                } label: {
                    ItemCheckbox(state: sub.done ? .done : .backlog, ticks: ticks).contentShape(Rectangle())
                }
                .buttonStyle(CheckPressStyle())
                .frame(width: 20, height: SubtasksField.rowHeight)
                .accessibilityLabel(sub.done ? Text("Mark as not done") : Text("Mark as done"))
                field
                grip
            }
        }
        .frame(maxWidth: .infinity, minHeight: SubtasksField.rowHeight, alignment: .leading)
        .background { SubtaskActiveFill(active: focused) }
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
    }

    private var field: some View {
        TextField("Subtask", text: $draft, axis: .vertical)
            .textFieldStyle(.plain)
            .foregroundStyle(ink)
            .focused(focus, equals: .row(sub.id))
            .padding(.vertical, SubtasksField.linePad)
            // The focus leaving is the commit. Return with any modifier,
            // so Option+Return does not put a newline in.
            .onSubmit { step(1) }
            .onKeyPress(.return) {
                step(1)
                return .handled
            }
            .onChange(of: draft) { old, new in
                if let text = oneLineEdit(old: old, new: new, submit: { step(1) }) { draft = text }
            }
            .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                let delta = press.key == .upArrow ? -1 : 1
                if press.modifiers.contains(.option) {
                    shift(delta)
                } else if caretAtEdge(up: delta < 0) {
                    step(delta)
                } else {
                    return .ignored
                }
                return .handled
            }
            // A fresh press only: a held Backspace empties this row and
            // stops, it does not run on up the list.
            .onKeyPress(keys: backspaceKeys, phases: .down) { _ in
                guard draft.isEmpty else { return .ignored }
                removed = true
                removeRow()
                return .handled
            }
            // Only the edit is cancelled; a second Escape is the panel's.
            .onKeyPress(.escape) {
                guard draft != sub.text else { return .ignored }
                draft = sub.text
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
            // Changed elsewhere (another device, an undo): shown,
            // unless this one is being typed in.
            .onChange(of: sub.text) { if !focused { draft = sub.text } }
    }

    /// Pointer only: the keyboard reorders with Option+Up / Down.
    private var grip: some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.textMuted)
            .frame(width: 20, height: SubtasksField.rowHeight)
            .contentShape(Rectangle())
            .opacity(dragged || (hovered && !dragging) ? 1 : 0)
            // Global: the row moves with the drag, so its own space
            // would feed the offset back into the translation.
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { gripMoved($0.translation.height) }
                    .onEnded { _ in gripReleased() }
            )
            .accessibilityHidden(true)
    }

    /// The row left: its text kept when it changed, and the row itself
    /// removed when it was emptied.
    private func finish() {
        guard !removed else { return }
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            removed = true
            removeOnly()
        } else if trimmed == sub.text {
            draft = sub.text
        } else {
            draft = trimmed
            commit(trimmed)
        }
    }
}
