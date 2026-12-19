// The item panel's notes (spec/notes-plan.md "Native clients"): plain
// text edited in place, under the files. It reads as the text it was
// and takes the caret on a click; nothing marks it as a field but the
// panel's faint fill behind it while it is under the pointer or has
// the caret.
//
// There is nothing to commit. What is typed is written a moment after
// the typing stops, and at once when the caret leaves, the panel turns
// to another item, or the app quits. A write is the text here beside
// the text the engine last had from here (`NotesDraft`,
// `Engine.editNotes`), which the engine merges onto the notes as they
// stand: notes changed on another device while these were being typed
// in keep both edits. Changed notes are put into the view only while
// it holds nothing unsent, the caret carried along.
//
// Undo, while the caret is here, is the text view's own (`EditUndo`
// finds it as it does any editing text). Once the caret has left, the
// stretch of typing is one step of the engine's history, in order with
// every other write.
//
// An `NSTextView` rather than SwiftUI's `TextEditor`: this has to
// replace its text under a caret it keeps, stand in a scrolling page
// at the height of its own text, and later draw marks and images
// (the plan's rich text).

import AppKit
import MonoplanMacKit
import SwiftUI

extension Notification.Name {
    /// The app is about to quit: whoever holds an edit the engine has
    /// not had writes it now, before the engine stops.
    static let writeUnsentEdits = Notification.Name("app.monoplan.writeUnsentEdits")
}

struct NotesField: View {
    /// The item's notes as the engine has them.
    let notes: String
    /// Make one write. `blocking` (the app is quitting) makes it
    /// before returning; the completion gets the notes as the write
    /// left them, nil when it failed.
    let write: (NotesWrite, _ blocking: Bool, @escaping (String?) -> Void) -> Void
    @State private var height: CGFloat = NotesText.lineHeight
    @State private var empty: Bool
    @State private var focused = false
    @State private var hovered = false

    init(notes: String, write: @escaping (NotesWrite, Bool, @escaping (String?) -> Void) -> Void) {
        self.notes = notes
        self.write = write
        _empty = State(initialValue: notes.isEmpty)
    }

    var body: some View {
        NotesText(notes: notes, write: write, height: $height, empty: $empty, focused: $focused)
            .frame(height: height)
            .overlay(alignment: .topLeading) {
                if empty {
                    Text("Notes")
                        .foregroundStyle(.textMuted)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            // Outset as the panel's boxes are, so the text stays in
            // line with the rows over it.
            .background {
                RoundedRectangle(cornerRadius: PanelBox.radius, style: .continuous)
                    .fill(Color.paneShade.opacity(focused || hovered ? 1 : 0))
                    .padding(.horizontal, -PanelBox.inset)
                    .padding(.vertical, -6)
            }
            .onHover { hovered = $0 }
    }
}

private struct NotesText: NSViewRepresentable {
    let notes: String
    let write: (NotesWrite, Bool, @escaping (String?) -> Void) -> Void
    @Binding var height: CGFloat
    @Binding var empty: Bool
    @Binding var focused: Bool

    static let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
    static var lineHeight: CGFloat { ceil(NSLayoutManager().defaultLineHeight(for: font)) }

    func makeCoordinator() -> Coordinator {
        Coordinator(notes: notes, write: write, height: $height, empty: $empty, focused: $focused)
    }

    func makeNSView(context: Context) -> NotesTextView {
        // TextKit 1, built by hand: the height is read off the layout
        // manager, and asking a default text view for one swaps its
        // text system under it.
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        let view = NotesTextView(frame: .zero, textContainer: container)
        view.isRichText = false
        view.importsGraphics = false
        view.allowsUndo = true
        view.drawsBackground = false
        view.font = Self.font
        view.textColor = .textPrimary
        view.textContainerInset = .zero
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.usesFindBar = false
        view.string = notes
        view.setAccessibilityLabel(String(localized: "Notes"))
        view.delegate = context.coordinator
        view.focusChanged = { [weak coordinator = context.coordinator] in coordinator?.focusChanged($0) }
        view.postsFrameChangedNotifications = true
        context.coordinator.attach(view)
        return view
    }

    func updateNSView(_ view: NotesTextView, context: Context) {
        context.coordinator.write = write
        context.coordinator.heard(notes)
    }

    static func dismantleNSView(_ view: NotesTextView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var write: (NotesWrite, Bool, @escaping (String?) -> Void) -> Void
        private var draft: NotesDraft
        /// The engine's notes as last handed in: only a change of them
        /// is news (the value held while a write was under way is
        /// older than that write).
        private var seen: String
        private weak var view: NotesTextView?
        private var idle: Timer?
        /// The text view's own history, so that replacing its text
        /// (which ends it) ends no other field's.
        private let undo = UndoManager()
        private var observers: [NSObjectProtocol] = []
        @Binding private var height: CGFloat
        @Binding private var empty: Bool
        @Binding private var focused: Bool

        /// How long after the last keystroke what was typed is written.
        private static let pause: TimeInterval = 0.8

        init(
            notes: String, write: @escaping (NotesWrite, Bool, @escaping (String?) -> Void) -> Void,
            height: Binding<CGFloat>, empty: Binding<Bool>, focused: Binding<Bool>
        ) {
            self.write = write
            draft = NotesDraft(notes: notes)
            seen = notes
            _height = height
            _empty = empty
            _focused = focused
        }

        func attach(_ view: NotesTextView) {
            self.view = view
            let center = NotificationCenter.default
            observers = [
                // A new width wraps the text anew.
                center.addObserver(forName: NSView.frameDidChangeNotification, object: view, queue: .main) {
                    [weak self] _ in self?.measure()
                },
                center.addObserver(forName: .writeUnsentEdits, object: nil, queue: .main) {
                    [weak self] _ in self?.writeBeforeQuitting()
                },
            ]
        }

        /// The view is going (another item, or the panel shut): what
        /// is unsent is written; nothing is left to show the answer.
        func detach() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            idle?.invalidate()
            guard let view else { return }
            if let write = draft.unsent(view.string) { self.write(write, false) { _ in } }
            self.view = nil
        }

        // MARK: Writing

        private func send() {
            idle?.invalidate()
            // Text still being composed (an input method's marked
            // text) is not text yet.
            guard let view, !view.hasMarkedText(), let write = draft.next(view.string) else { return }
            self.write(write, false) { [weak self] merged in self?.wrote(merged) }
        }

        private func wrote(_ merged: String?) {
            guard let view else { return }
            if let shown = draft.wrote(merged, text: view.string) { show(shown) }
            // Typed on while it was under way: after the next pause,
            // or now if the caret has left since. A failed write waits
            // for the next change.
            guard merged != nil, draft.unsent(view.string) != nil else { return }
            if view.window?.firstResponder === view { schedule() } else { send() }
        }

        private func schedule() {
            idle?.invalidate()
            idle = Timer.scheduledTimer(withTimeInterval: Self.pause, repeats: false) { [weak self] _ in
                self?.send()
            }
        }

        private func writeBeforeQuitting() {
            idle?.invalidate()
            guard let view, let write = draft.unsent(view.string) else { return }
            self.write(write, true) { _ in }
        }

        // MARK: Reading

        /// The panel was read again.
        func heard(_ notes: String) {
            guard notes != seen else { return }
            seen = notes
            guard let view, !view.hasMarkedText() else { return }
            if let shown = draft.heard(notes, text: view.string) { show(shown) }
        }

        /// Put `text` in the view, the selection carried through the
        /// change. The view's undo history was of the text replaced.
        private func show(_ text: String) {
            guard let view else { return }
            let old = view.string
            let selection = view.selectedRange()
            let start = NotesDraft.caret(selection.location, from: old, to: text)
            let end = NotesDraft.caret(selection.location + selection.length, from: old, to: text)
            view.string = text
            view.setSelectedRange(NSRange(location: start, length: max(0, end - start)))
            undo.removeAllActions()
            changed()
        }

        // MARK: The view

        /// The text is another: whether the placeholder shows, and
        /// the height. Told to SwiftUI after the update that may have
        /// brought us here, not inside it.
        private func changed() {
            guard let view else { return }
            let isEmpty = view.string.isEmpty
            DispatchQueue.main.async { [weak self] in
                guard let self, self.empty != isEmpty else { return }
                self.empty = isEmpty
            }
            measure()
        }

        /// The height of the text at the view's width, a line at least.
        private func measure() {
            guard let view, view.bounds.width > 0,
                  let layout = view.layoutManager, let container = view.textContainer
            else { return }
            layout.ensureLayout(for: container)
            let fits = max(NotesText.lineHeight, ceil(layout.usedRect(for: container).height))
            DispatchQueue.main.async { [weak self] in
                guard let self, self.height != fits else { return }
                self.height = fits
            }
        }

        func focusChanged(_ has: Bool) {
            DispatchQueue.main.async { [weak self] in self?.focused = has }
            guard !has else { return }
            // The caret left: write now, and the next stretch of
            // typing is another Undo. With a write under way, its
            // answer sends the rest.
            send()
            draft.endSession()
            undo.removeAllActions()
        }

        // MARK: NSTextViewDelegate

        func textDidChange(_ notification: Notification) {
            changed()
            schedule()
        }

        func undoManager(for view: NSTextView) -> UndoManager? { undo }

        func textView(_ view: NSTextView, doCommandBy selector: Selector) -> Bool {
            // Escape is the panel's (it shuts), as from the title; the
            // text view's own use of it is word completion.
            guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
            let next = view.nextResponder
            view.window?.makeFirstResponder(nil)
            next?.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: nil)
            return true
        }
    }
}

/// The text view, telling when it takes and gives up the caret.
final class NotesTextView: NSTextView {
    var focusChanged: ((Bool) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { focusChanged?(true) }
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { focusChanged?(false) }
        return resigned
    }
}
