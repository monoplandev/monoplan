// A new item typed in among a list's rows, or a board lane's cards:
// the one draft behaviour both have (`spec/mac-dnd-plan.md` "New-item
// row", `spec/board.md` "Capture"), the web's draft row and draft card.
//
// A draft is on demand: N (below the topmost selected row, over the
// first with none), a lane's "+" (its top), ↓ past the last row (the
// end). It sits in the list's trailer slot (`DndListView.setTrailer
// (above:)`), over the row `above`, and what is typed in it is made
// straight above the list's open item `before` (nil: the list's end),
// so a run made by Return keeps its order. In a list the two are the
// same row; in a lane `above` is the lane's next card and `before` the
// list's next open item, whatever lane it is in.
//
// While a draft is open no row is selected and the item panel is the
// new item's page (`DraftCapture`, `MainWindowModel.draftBegan`).
// Return with a title makes it and carries on with an empty draft in
// the same place; Escape makes it and ends there, the item selected;
// the keyboard leaving makes it and ends. With no title each just ends
// (↑ for the row above). A list's slot rests, when no draft is open
// and no title waits, as a row at its end saying where to type
// (`rest`, `DraftRest`); a press on it opens a draft there. A lane's
// slot has no rest: empty, it is nothing. A title sent waits in the slot, drawn as the
// row or card it will be (selected, by Escape), until the item's row
// lands in its place (`take`): the row takes over in the same pass, so
// nothing under it moves.

import AppKit
import MonoplanCore
import MonoplanDnd

/// How a draft's title was sent.
enum DraftEnd: Equatable {
    /// Return: a fresh draft follows in the same place.
    case returned
    /// Escape: the item is selected.
    case escaped
    /// The keyboard went elsewhere, by this press (in the window's
    /// coordinates) if one took it.
    case left(NSPoint?)
    /// What the draft was on went away (another list, a lane hidden).
    case away
}

/// What a draft tells the window's model as it goes, so the panel can
/// show the item being typed (`ItemCapture`).
struct DraftCapture {
    /// A draft opened, its items to go straight above the list's open
    /// item given (nil: at the end).
    let began: (_ before: String?) -> Void
    /// Its title, as typed.
    let typed: (String) -> Void
    /// A title was sent, to be made above `before`.
    let submitted: (_ text: String, _ before: String?, DraftEnd) -> Void
    /// The draft was left with nothing typed: by Escape (`cancelled`),
    /// by the press given, or otherwise.
    let ended: (_ cancelled: Bool, _ click: NSPoint?) -> Void
}

/// How a draft's typing ended, as its editor says.
enum DraftEditorEnd {
    case returned
    case escaped
    /// ↑ with nothing typed.
    case up
    /// The editor lost the keyboard, to this press if one took it.
    case left(NSPoint?)
}

/// The view a draft's title is typed in: a row's field or a card's.
protocol DraftEditor: NSView {
    /// The slot's height while it is open.
    var height: CGFloat { get }
    /// `height` changed.
    var resized: () -> Void { get set }
    var typed: (String) -> Void { get set }
    /// The typing ended, with the title as it stands (trimmed, on one
    /// line; empty for none).
    var finished: (String, DraftEditorEnd) -> Void { get set }
    func focus()
    /// Return sent the title: empty again, the keyboard kept.
    func clear()
}

/// A list's draft: one per `DndListView`.
final class DraftSlot {
    private weak var list: DndListView?
    /// Nil: the list takes no new items, and nothing opens.
    var capture: DraftCapture? {
        didSet { if (oldValue == nil) != (capture == nil), rest != nil { sync(render: true) } }
    }
    /// What the slot shows with no draft open and no title waiting, at
    /// the list's end, `height` tall; nil for nothing (a lane).
    var rest: (view: NSView, height: CGFloat)? {
        didSet { sync(render: true) }
    }
    private let makeEditor: () -> DraftEditor
    /// A title sent, drawn as the row or card it will be (`selected`:
    /// as the selection), `heldHeight` tall.
    private let makeHeld: (_ text: String, _ selected: Bool) -> NSView
    private let heldHeight: CGFloat
    /// A title sent waits in the slot until its row lands there. False
    /// where the row lands elsewhere (Done's log: under the draft).
    var holds = true
    /// The draft stays over the list's first row as rows land there
    /// (Done's log: the newest is first, and goes under the draft).
    var leads = false
    /// Before a draft opens: the host gives up the list's selection,
    /// quietly (the capture takes the panel from it).
    var opening: () -> Void = {}
    /// ↑ out of an empty draft: select this row.
    var selectRow: (String) -> Void = { _ in }
    /// The slot's height changed (a lane's ground follows it).
    var resized: () -> Void = {}

    private var editor: DraftEditor?
    /// Titles sent and not yet rows, oldest first.
    private var held: [(serial: Int, view: NSView)] = []
    private var serial = 0
    private let stack = DraftStack()
    private var above: String?
    private var before: String?

    init(
        list: DndListView, heldHeight: CGFloat, makeEditor: @escaping () -> DraftEditor,
        makeHeld: @escaping (String, Bool) -> NSView
    ) {
        self.list = list
        self.heldHeight = heldHeight
        self.makeEditor = makeEditor
        self.makeHeld = makeHeld
    }

    /// A draft is being typed in.
    var isOpen: Bool { editor != nil }
    /// The slot's height: the titles waiting and the draft.
    var height: CGFloat { CGFloat(held.count) * heldHeight + (editor?.height ?? 0) }

    /// Open a draft over the row `above` (nil: after the last), its
    /// items made above the list's open item `before` (nil: the end).
    /// One already open keeps its text and its place, and takes the
    /// keyboard. False where the list takes no new items.
    @discardableResult
    func open(above: String?, before: String?) -> Bool {
        guard let capture, let list else { return false }
        if let editor {
            editor.focus()
            return true
        }
        opening()
        // A run still landing elsewhere is let go of where it is.
        if !held.isEmpty, above != self.above { dropHeld() }
        self.above = above
        self.before = before
        let editor = makeEditor()
        editor.resized = { [weak self, weak editor] in
            guard let self, let editor, self.editor === editor else { return }
            self.sync(render: true)
        }
        editor.typed = { [weak self, weak editor] text in
            guard let self, let editor, self.editor === editor else { return }
            self.capture?.typed(text)
        }
        editor.finished = { [weak self, weak editor] text, end in
            guard let self, let editor, self.editor === editor else { return }
            self.finish(text, end)
        }
        self.editor = editor
        sync(render: true)
        // At the top of the list it goes to its top, so the first row is
        // the one under it; elsewhere it scrolls only as far as needed.
        if above != nil, above == list.order.first { list.scrollToTop() } else { list.scrollToTrailer() }
        list.layoutSubtreeIfNeeded()
        capture.began(before)
        editor.focus()
        return true
    }

    /// What the draft is on is going away: a title typed is sent, and
    /// the slot is emptied at once.
    func flush() {
        if let editor {
            self.editor = nil
            let text = currentText(editor)
            if !text.isEmpty { capture?.submitted(text, before, .away) }
            resign(editor)
        }
        held.removeAll()
        sync(render: true)
    }

    /// The list is taking `order`, before it renders it: each item it
    /// gains takes the place of a title waiting for it (the oldest
    /// first), so the rows under the slot stay where they are. True
    /// when one did: the host renders the order without sliding.
    func take(_ order: [String]) -> Bool {
        if leads, editor != nil, above != order.first {
            above = order.first
            sync(render: false)
        }
        guard !held.isEmpty, let list else { return false }
        let had = Set(list.order)
        let gained = order.lazy.filter { !had.contains($0) }.count
        guard gained > 0 else { return false }
        for entry in held.prefix(gained) { entry.view.removeFromSuperview() }
        held.removeFirst(min(gained, held.count))
        sync(render: false)
        return true
    }

    // MARK: Ending

    private func finish(_ text: String, _ end: DraftEditorEnd) {
        guard let list else { return }
        switch end {
        case .returned where !text.isEmpty:
            capture?.submitted(text, before, .returned)
            hold(text, selected: false)
            editor?.clear()
            sync(render: true)
            list.scrollToTrailer()
        case .escaped where !text.isEmpty:
            close(sending: text, by: .escaped, selected: true)
        case .left(let click) where !text.isEmpty:
            close(sending: text, by: .left(click), selected: false)
        case .returned, .escaped, .up, .left:
            // Nothing typed: the draft goes, after the press that may
            // have ended it has found its row where the pointer saw it.
            let above = self.above
            let editor = self.editor
            self.editor = nil
            if case .left = end {} else if let editor { resign(editor) }
            var click: NSPoint?
            if case .left(let at) = end { click = at }
            capture?.ended(end.isEscape, click)
            if case .up = end { selectAbove(above, in: list) }
            // A log's Escape lands on the newest row, the one under it.
            if leads, end.isEscape, let first = list.order.first { selectRow(first) }
            DispatchQueue.main.async { [weak self] in self?.sync(render: true) }
        }
    }

    /// A title sent by the draft ending: it waits in the slot, the
    /// draft goes and the keyboard with it.
    private func close(sending text: String, by end: DraftEnd, selected: Bool) {
        let editor = self.editor
        self.editor = nil
        capture?.submitted(text, before, end)
        hold(text, selected: selected)
        guard case .left = end else {
            if let editor { resign(editor) }
            sync(render: true)
            return
        }
        // After the press that took the keyboard has found its row.
        DispatchQueue.main.async { [weak self] in self?.sync(render: true) }
    }

    /// The keyboard back to the list, from an editor no longer the
    /// slot's (so its end of editing says nothing more).
    private func resign(_ editor: DraftEditor) {
        guard let list, let window = list.window,
              let responder = window.firstResponder as? NSView, responder.isDescendant(of: editor) else { return }
        window.makeFirstResponder(list)
    }

    private func selectAbove(_ above: String?, in list: DndListView) {
        let order = list.order
        let at = above.flatMap { order.firstIndex(of: $0) } ?? order.count
        guard at > 0 else { return }
        selectRow(order[at - 1])
    }

    private func currentText(_ editor: DraftEditor) -> String {
        (editor as? DraftTitled)?.title ?? ""
    }

    // MARK: Held titles

    private func hold(_ text: String, selected: Bool) {
        guard holds else { return }
        serial += 1
        let entry = (serial: serial, view: makeHeld(text, selected))
        held.append(entry)
        // A write that failed lands nothing: the title does not wait
        // for ever.
        let mine = entry.serial
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, let at = self.held.firstIndex(where: { $0.serial == mine }) else { return }
            self.held[at].view.removeFromSuperview()
            self.held.remove(at: at)
            self.sync(render: true)
        }
    }

    private func dropHeld() {
        for entry in held { entry.view.removeFromSuperview() }
        held.removeAll()
    }

    // MARK: Layout

    /// The stack in the list's trailer: the titles waiting, then the
    /// draft. `render`: the list lays out now (false: the host's next
    /// render does, with the order it is taking).
    private func sync(render: Bool) {
        guard let list else { return }
        let views = held.map(\.view) + (editor.map { [$0 as NSView] } ?? [])
        stack.show(views, heights: held.map { _ in heldHeight } + (editor.map { [$0.height] } ?? []))
        if views.isEmpty {
            above = nil
            if let rest, capture != nil {
                list.setTrailer(rest.view, height: rest.height, above: nil, render: render)
            } else {
                list.setTrailer(nil, render: render)
            }
        } else {
            list.setTrailer(stack, height: height, above: above, render: render)
        }
        resized()
    }
}

private extension DraftEditorEnd {
    var isEscape: Bool {
        if case .escaped = self { return true }
        return false
    }
}

/// An editor whose title the slot can read when it is flushed.
protocol DraftTitled {
    var title: String { get }
}

/// The trailer's content: views one under another, each its height,
/// in the order given (not the order they were added in: a title sent
/// by Return is added after the draft it goes above).
private final class DraftStack: NSView {
    private var views: [NSView] = []
    private var heights: [CGFloat] = []
    override var isFlipped: Bool { true }

    func show(_ views: [NSView], heights: [CGFloat]) {
        for view in subviews where !views.contains(where: { $0 === view }) { view.removeFromSuperview() }
        for view in views where view.superview !== self { addSubview(view) }
        self.views = views
        self.heights = heights
        place()
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        place()
    }

    private func place() {
        var y: CGFloat = 0
        for (view, height) in zip(views, heights) {
            view.frame = NSRect(x: 0, y: y, width: bounds.width, height: height)
            y += height
        }
    }
}

/// A title sent and not yet a row: the row or card it will be, and the
/// list's selection under it when Escape is to select it (as a
/// selected `DndRowView` draws it).
final class DraftHeld: NSView {
    private let content: NSView
    private let selected: Bool
    private weak var list: DndListView?
    override var isFlipped: Bool { true }

    init(content: NSView, selected: Bool, list: DndListView) {
        self.content = content
        self.selected = selected
        self.list = list
        super.init(frame: .zero)
        content.autoresizingMask = [.width, .height]
        addSubview(content)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not built from a nib") }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        // A selected row's inks.
        let light = list?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) != .darkAqua
        appearance = !selected ? nil : light ? list?.lightSelectionAppearance : list?.darkSelectionAppearance
    }

    override func layout() {
        super.layout()
        content.frame = bounds
    }

    override func draw(_ dirtyRect: NSRect) {
        guard selected, let list else { return }
        list.selectionColor.setFill()
        var rect = bounds.insetBy(dx: list.selectionInset, dy: 0)
        rect.size.height -= list.model.config.placeholderGap
        let r = list.selectionRadius
        NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
    }
}
