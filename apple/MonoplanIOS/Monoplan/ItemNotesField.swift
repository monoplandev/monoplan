// The item page's notes, edited where they are shown
// (spec/notes-plan.md §4, "iOS"): Markdown drawn formatted in a text
// view (`NotesTextView`) that grows with it, with a bar over the
// keyboard (`NotesBar`). A tap puts the caret in; a drag on the page
// puts the keyboard down (no tick). There is nothing to cancel: what
// was typed is written a moment after the typing stops, and at once
// when the caret leaves, the page is left, or the app leaves the
// screen. A binned item's notes are the same view, read only. The files
// its lines name are rows among the text (`NotesFiles.swift`).
//
// A write is the text here beside the notes as the engine last had
// them from here (`NotesDraft`, `Engine.editNotes`), which the engine
// merges onto the notes as they stand: notes changed on another device
// meanwhile keep both edits. Changed notes are put into the view only
// while it holds nothing unsent, the caret carried along.

import MonoplanCore
import MonoplanMacKit
import MonoplanNotes
import SwiftUI

struct ItemNotesField: View {
    @EnvironmentObject private var model: AppModel
    let ref: ItemRef
    /// The notes as the engine has them.
    let notes: String
    var readOnly = false
    let files: NotesFiles
    /// Where the page's pickers hand their files in.
    let door: NotesFileDoor
    /// Bring up a picker, for files at the caret.
    let pick: (AttachSource) -> Void
    /// The caret is in the field. The page sets it to start typing (a
    /// capture's way in).
    @Binding var editing: Bool
    @State private var empty: Bool

    init(
        ref: ItemRef, notes: String, readOnly: Bool = false, files: NotesFiles, door: NotesFileDoor,
        editing: Binding<Bool>, pick: @escaping (AttachSource) -> Void
    ) {
        self.ref = ref
        self.notes = notes
        self.readOnly = readOnly
        self.files = files
        self.door = door
        self.pick = pick
        _editing = editing
        _empty = State(initialValue: notes.isEmpty)
    }

    var body: some View {
        NotesEditor(
            notes: notes, readOnly: readOnly, files: files, door: door, pick: pick, editing: $editing, empty: $empty
        ) { write, done in
            model.editNotes(ref, base: write.base, text: write.text, session: write.session, done: done)
        }
        .notesPlaceholder(empty)
    }
}

/// A capture's notes (`ItemCaptureView`): the same editor on an item
/// that does not exist yet. What is typed is held by the capture, as it
/// is typed, and written with the item; from then on the item's page has
/// the notes. No files until there is an item to own them.
struct CaptureNotesField: View {
    @Binding var notes: String
    let door: NotesFileDoor
    @Binding var editing: Bool
    @State private var empty = true

    private struct NoItem: Error {}

    var body: some View {
        NotesEditor(
            notes: notes, readOnly: false, files: Self.files, door: door, pick: { _ in }, editing: $editing,
            empty: $empty, pause: 0
        ) { write, done in
            notes = write.text
            done(write.text)
        }
        .notesPlaceholder(empty)
    }

    private static let files = NotesFiles(
        own: [], canAttach: false,
        find: { _, done in done(.success(nil)) },
        attach: { _, _, done in done(.failure(NoItem())) },
        attachFailed: { _ in },
        open: { _, done in done(.failure(NoItem())) },
        says: engineErrorMessage)
}

private extension View {
    /// "Notes" where the notes will be, while there are none.
    func notesPlaceholder(_ empty: Bool) -> some View {
        overlay(alignment: .topLeading) {
            if empty {
                Text("Notes")
                    .foregroundStyle(.tertiary)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

struct NotesEditor: UIViewRepresentable {
    let notes: String
    let readOnly: Bool
    let files: NotesFiles
    let door: NotesFileDoor
    let pick: (AttachSource) -> Void
    @Binding var editing: Bool
    @Binding var empty: Bool
    /// How long after the last keystroke what was typed is written;
    /// none, and each change is written as it is made.
    var pause: TimeInterval = 0.8
    /// Make one write; the completion gets the notes as the write left
    /// them, nil when it failed.
    let write: (NotesWrite, @escaping (String?) -> Void) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> NotesTextView {
        let view = NotesTextView(notes: notes, files: files)
        view.isEditable = !readOnly
        view.owner = context.coordinator
        context.coordinator.view = view
        door.view = view
        return view
    }

    func updateUIView(_ view: NotesTextView, context: Context) {
        if view.isEditable == readOnly { view.isEditable = !readOnly }
        view.take(files)
        context.coordinator.update(self)
    }

    static func dismantleUIView(_ view: NotesTextView, coordinator: Coordinator) {
        coordinator.detach()
    }

    /// The height of the text, and a row's to aim at.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: NotesTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0, width.isFinite else { return nil }
        let fits = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: max(44, ceil(fits.height)))
    }

    @MainActor
    final class Coordinator: NotesTextViewOwner {
        private var field: NotesEditor
        private var draft: NotesDraft
        /// The engine's notes as last handed in: only a change of them
        /// is news (the value held while a write was under way is older
        /// than that write).
        private var seen: String
        private var asked = false
        private var active = true
        private var idle: Timer?
        private var observers: [NSObjectProtocol] = []
        weak var view: NotesTextView?

        init(_ field: NotesEditor) {
            self.field = field
            draft = NotesDraft(notes: field.notes)
            seen = field.notes
            let center = NotificationCenter.default
            observers = [
                // The app may not come back from the background.
                center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: nil) {
                    [weak self] _ in MainActor.assumeIsolated { self?.activeChanged(false) }
                },
                center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) {
                    [weak self] _ in MainActor.assumeIsolated { self?.activeChanged(true) }
                },
            ]
        }

        private var text: String { view?.textStorage.string ?? draft.base }

        func update(_ field: NotesEditor) {
            self.field = field
            if field.notes != seen, let view, !view.isComposing {
                seen = field.notes
                view.askFilesAgain()
                if let shown = draft.heard(field.notes, text: text) { show(shown) }
            }
            // Only when the page asks anew: the caret's own coming and
            // going is told to the page later than it is so.
            guard field.editing != asked else { return }
            asked = field.editing
            let wants = asked
            DispatchQueue.main.async { [weak self] in
                guard let self, let view = self.view, self.asked == wants, view.isFirstResponder != wants else { return }
                if wants { _ = view.becomeFirstResponder() } else { _ = view.resignFirstResponder() }
            }
        }

        /// The page is going: what is unsent is written, and nothing is
        /// left to show the answer.
        func detach() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            idle?.invalidate()
            if view != nil, let write = draft.unsent(text) { field.write(write) { _ in } }
            view?.isGone = true
            view = nil
        }

        private func activeChanged(_ active: Bool) {
            self.active = active
            if !active { send() }
        }

        private func show(_ notes: String) {
            view?.show(notes)
            tellEmpty()
        }

        /// Told to SwiftUI after the update that may have brought us here.
        private func tellEmpty() {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let isEmpty = self.text.isEmpty
                if self.field.empty != isEmpty { self.field.empty = isEmpty }
            }
        }

        // MARK: Writing

        private func send() {
            idle?.invalidate()
            // Text still being composed is not text yet.
            guard let view, !view.isComposing, let write = draft.next(text) else { return }
            field.write(write) { [weak self] merged in self?.wrote(merged) }
        }

        private func wrote(_ merged: String?) {
            guard let view else { return }
            if let shown = draft.wrote(merged, text: text) { show(shown) }
            // Typed on while it was under way: after the next pause, or
            // now if the caret has left since. A failed write waits for
            // the next change.
            guard merged != nil, draft.unsent(text) != nil else { return }
            if view.isFirstResponder, active { schedule() } else { send() }
        }

        private func schedule() {
            idle?.invalidate()
            guard field.pause > 0 else { return send() }
            idle = Timer.scheduledTimer(withTimeInterval: field.pause, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.send() }
            }
        }

        // MARK: NotesTextViewOwner

        func notesChanged() {
            tellEmpty()
            schedule()
        }

        func notesFocusChanged(_ has: Bool) {
            asked = has
            DispatchQueue.main.async { [weak self] in
                guard let self, self.asked == has, self.field.editing != has else { return }
                self.field.editing = has
            }
            // The caret left: written now, and the next stretch of
            // typing is another step of the engine's history.
            if !has { endStretch() }
        }

        func notesTicked() { endStretch() }

        func notesLanded() {
            if view?.isFirstResponder == true { send() } else { endStretch() }
        }

        func notesPick(_ source: AttachSource) { field.pick(source) }

        private func endStretch() {
            send()
            draft.endSession()
        }
    }
}
