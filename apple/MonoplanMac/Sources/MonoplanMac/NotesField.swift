// The item panel's notes (spec/notes-plan.md §4, "Native clients"):
// Markdown edited in place, its files among it (`NotesFiles.swift`). The text is the Markdown
// itself, drawn formatted (`NotesLook`) with its marks never shown; what
// the keys do to it is the core's (`NotesRules`), by what is seen. It
// reads as the text it was and takes the caret on a click; nothing
// marks it as a field.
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
// at the height of its own text, hide the marks, and draw the bullets
// and boxes.

import AppKit
import MonoplanCore
import MonoplanMacKit
import MonoplanNotes
import SwiftUI

extension Notification.Name {
    /// The app is about to quit: whoever holds an edit the engine has
    /// not had writes it now, before the engine stops.
    static let writeUnsentEdits = Notification.Name("app.monoplan.writeUnsentEdits")
}

struct NotesField: View {
    /// The item's notes as the engine has them.
    let notes: String
    /// A binned item's: shown, not edited.
    let locked: Bool
    let files: NotesFiles
    /// Make one write. `blocking` (the app is quitting) makes it
    /// before returning; the completion gets the notes as the write
    /// left them, nil when it failed.
    let write: (NotesWrite, _ blocking: Bool, @escaping (String?) -> Void) -> Void
    /// Short or empty notes stand at two lines, for more to click on.
    static let minHeight = 2 * NotesLook.lineHeight
    @State private var height: CGFloat = Self.minHeight
    @State private var empty: Bool

    init(
        notes: String, locked: Bool = false, files: NotesFiles,
        write: @escaping (NotesWrite, Bool, @escaping (String?) -> Void) -> Void
    ) {
        self.notes = notes
        self.locked = locked
        self.files = files
        self.write = write
        _empty = State(initialValue: notes.isEmpty)
    }

    var body: some View {
        NotesText(notes: notes, locked: locked, files: files, write: write,
                  height: $height, empty: $empty)
            .frame(height: height)
            .overlay(alignment: .topLeading) {
                if empty {
                    Text("Notes")
                        .foregroundStyle(.textMuted)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

private struct NotesText: NSViewRepresentable {
    let notes: String
    let locked: Bool
    let files: NotesFiles
    let write: (NotesWrite, Bool, @escaping (String?) -> Void) -> Void
    @Binding var height: CGFloat
    @Binding var empty: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(notes: notes, files: files, write: write, height: $height, empty: $empty)
    }

    func makeNSView(context: Context) -> NotesTextView {
        // TextKit 1, built by hand: the height is read off the layout
        // manager, and asking a default text view for one swaps its
        // text system under it.
        let storage = NSTextStorage()
        let layout = NotesLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        let view = NotesTextView(frame: .zero, textContainer: container)
        view.isRichText = false
        view.importsGraphics = false
        view.allowsUndo = true
        view.isEditable = !locked
        view.drawsBackground = false
        view.font = NotesLook.mac.body
        view.textColor = .textPrimary
        view.textContainerInset = .zero
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.usesFindBar = false
        // Both would rewrite marks as they are typed.
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.string = notes
        view.setAccessibilityLabel(String(localized: "Notes"))
        view.delegate = context.coordinator
        view.notes = context.coordinator
        storage.delegate = context.coordinator
        view.postsFrameChangedNotifications = true
        context.coordinator.attach(view)
        return view
    }

    func updateNSView(_ view: NotesTextView, context: Context) {
        context.coordinator.write = write
        if view.isEditable == locked { view.isEditable = !locked }
        context.coordinator.take(files)
        context.coordinator.heard(notes)
    }

    static func dismantleNSView(_ view: NotesTextView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class Coordinator: NSObject, NSTextViewDelegate, NSTextStorageDelegate, NotesTextViewOwner,
        NotesUploadsField {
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

        /// The characters changed since the look was last laid on, as
        /// distances from the start and from the end.
        private var dirty: (head: Int, tail: Int)?
        private var hasCaret = false
        /// The style picked at the caret (⌘B with nothing selected),
        /// for what is typed there next. Gone once the caret moves.
        private var typingStyle: NotesStyle?
        /// An edit is being made: the caret goes where it says.
        private var editing = false
        /// The `/` menu, while it is open.
        private var slash: SlashMenu?
        /// The format bar, while there is a selection to show it over.
        private var bar: NotesFormatBar?
        /// The window is not the one typed in (⌘K's box is, or another
        /// window): no bar.
        private var away = false
        private let book: NotesFileBook
        private let uploads = NotesUploads()

        /// How long after the last keystroke what was typed is written.
        private static let pause: TimeInterval = 0.8

        init(
            notes: String, files: NotesFiles, write: @escaping (NotesWrite, Bool, @escaping (String?) -> Void) -> Void,
            height: Binding<CGFloat>, empty: Binding<Bool>
        ) {
            self.write = write
            draft = NotesDraft(notes: notes)
            seen = notes
            book = NotesFileBook(host: files)
            _height = height
            _empty = empty
        }

        func attach(_ view: NotesTextView) {
            self.view = view
            uploads.field = self
            book.changed = { [weak view] in view?.needsDisplay = true }
            // A picture came, or is a card after all: its line is
            // another height.
            book.relaid = { [weak self] in
                self?.restyleAll()
                self?.changed()
            }
            restyleAll()
            let center = NotificationCenter.default
            observers = [
                // A new width wraps the text anew.
                center.addObserver(forName: NSView.frameDidChangeNotification, object: view, queue: .main) {
                    [weak self] _ in
                    self?.fitPictures()
                    self?.measure()
                    self?.followBar()
                },
                // The page scrolled: the bar goes with its selection.
                center.addObserver(forName: NSView.boundsDidChangeNotification, object: nil, queue: .main) {
                    [weak self] note in
                    guard let self, self.bar != nil,
                          note.object as? NSClipView === self.view?.enclosingScrollView?.contentView
                    else { return }
                    self.placeBar()
                },
                center.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) {
                    [weak self] note in
                    guard let self, let window = self.view?.window, note.object as? NSWindow === window else { return }
                    self.away = true
                    self.closeBar()
                },
                center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) {
                    [weak self] note in
                    guard let self, let window = self.view?.window, note.object as? NSWindow === window else { return }
                    self.away = false
                    self.placeBar()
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
            closeSlash()
            closeBar()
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
            book.askAgain()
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
            uploads.carry({ NotesDraft.caret($0, from: old, to: text) }) { view.string = text }
            restyleAll()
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
        /// The caret came to, or left, the place after the file that
        /// ends the notes: its line under the card is room to be had.
        func fileEndChanged() { measure() }

        private func measure() {
            guard let view, view.bounds.width > 0,
                  let layout = view.layoutManager, let container = view.textContainer
            else { return }
            layout.ensureLayout(for: container)
            let fits = max(NotesField.minHeight, ceil(layout.usedRect(for: container).height)
                + CGFloat(uploads.countAtEnd(of: view.string as NSString)) * NotesRowLook.rowHeight
                + view.endCaretRoom)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.height != fits else { return }
                self.height = fits
            }
        }

        func focusChanged(_ has: Bool) {
            hasCaret = has
            if !has { closeSlash() }
            placeBar()
            guard !has else { return }
            uploads.landWaiting()
            // The caret left: write now, and the next stretch of
            // typing is another Undo. With a write under way, its
            // answer sends the rest.
            send()
            draft.endSession()
            undo.removeAllActions()
        }

        // MARK: NSTextViewDelegate

        func textDidChange(_ notification: Notification) {
            restyle()
            followSlash()
            changed()
            schedule()
            uploads.landWaiting()
        }

        func undoManager(for view: NSTextView) -> UndoManager? { undo }

        func textView(_ view: NSTextView, doCommandBy selector: Selector) -> Bool {
            let text = view.string as NSString
            let selection = view.selectedRange()
            if view.hasMarkedText() { return false }
            if slash != nil, slashCommand(selector) { return true }
            if !view.isEditable, selector != #selector(NSResponder.cancelOperation(_:)) { return false }
            switch selector {
            case #selector(NSResponder.cancelOperation(_:)):
                // Escape is the panel's (it shuts), as from the title;
                // the text view's own use of it is word completion.
                let next = view.nextResponder
                view.window?.makeFirstResponder(nil)
                next?.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: nil)
                return true
            case #selector(NSResponder.insertNewline(_:)):
                return key(.newline)
            case #selector(NSResponder.insertLineBreak(_:)):
                // ⇧Return: a line break, no list going on.
                run(.lineBreak)
                return true
            case #selector(NSResponder.insertTab(_:)):
                return key(.indent)
            case #selector(NSResponder.insertBacktab(_:)):
                return key(.outdent)
            case #selector(NSResponder.deleteBackward(_:)), #selector(NSResponder.deleteForward(_:)),
                 #selector(NSResponder.deleteWordBackward(_:)), #selector(NSResponder.deleteWordForward(_:)),
                 #selector(NSResponder.deleteToBeginningOfLine(_:)), #selector(NSResponder.deleteToEndOfLine(_:)),
                 #selector(NSResponder.deleteToEndOfParagraph(_:)):
                return delete(selector, text, selection)
            default:
                return false
            }
        }

        /// The caret, and a selection's start, never stand where only
        /// marks are between them and where they are seen to be.
        func textView(_ view: NSTextView, willChangeSelectionFromCharacterRange old: NSRange,
                      toCharacterRange new: NSRange) -> NSRange {
            guard !editing, !view.hasMarkedText(), (view as? NotesTextView)?.isStepping != true else { return new }
            let text = view.string as NSString
            var placed = NotesRules.selection(text, for: new)
            // A file's card is selected whole: the caret stands after it.
            if placed.length == 0 { placed.location = NotesFileCaret.place(text, at: placed.location) }
            return placed
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !editing, let view, !view.hasMarkedText() else { return }
            typingStyle = nil
            takeLineLook()
            followSlash()
            placeBar()
        }

        /// Backspace, Delete and their word and line forms.
        private func delete(_ selector: Selector, _ text: NSString, _ selection: NSRange) -> Bool {
            guard let view else { return false }
            let forward = [#selector(NSResponder.deleteForward(_:)), #selector(NSResponder.deleteWordForward(_:)),
                           #selector(NSResponder.deleteToEndOfLine(_:)), #selector(NSResponder.deleteToEndOfParagraph(_:)),
            ].contains(selector)
            if selection.length > 0 { return remove(selection) }
            let line = NotesRules.line(text, at: selection.location)
            if line.kind == .file {
                // After the file that ends the notes nothing is
                // selected: Backspace goes back onto the card, and
                // there is nothing on for Delete.
                if NotesFileCaret.isEnd(text, at: selection.location) {
                    if !forward { view.setSelectedRange(NSRange(location: line.range.location, length: 0)) }
                    return true
                }
                // On a card either key takes the card out, whichever
                // side of it the caret is kept on.
                let before = selection.location == line.range.location
                make(NotesRules.run(before ? .deleteForward : .backspace, text, selection))
                return true
            }
            // A file is one character to every form of it.
            let one = line.kind == .file
                || [#selector(NSResponder.deleteBackward(_:)), #selector(NSResponder.deleteForward(_:))].contains(selector)
            // At a line's edge every form of it joins the lines.
            if one || !NotesRules.hasCharacter(text, at: selection.location, forward: forward) {
                let edit = NotesRules.run(forward ? .deleteForward : .backspace, text, selection)
                if edit?.asIs == true { return false }
                make(edit)
                return true
            }
            guard line.prefix.length > 0 || !line.spans.isEmpty else { return false }
            switch selector {
            case #selector(NSResponder.deleteWordBackward(_:)): view.moveWordBackwardAndModifySelection(nil)
            case #selector(NSResponder.deleteWordForward(_:)): view.moveWordForwardAndModifySelection(nil)
            case #selector(NSResponder.deleteToBeginningOfLine(_:)): view.moveToBeginningOfLineAndModifySelection(nil)
            case #selector(NSResponder.deleteToEndOfLine(_:)): view.moveToEndOfLineAndModifySelection(nil)
            default: view.moveToEndOfParagraphAndModifySelection(nil)
            }
            let taken = NSIntersectionRange(view.selectedRange(), line.content)
            if !remove(taken) { view.insertText("", replacementRange: taken) }
            return true
        }

        /// Take out what is seen in `range`. False when the view can.
        private func remove(_ range: NSRange) -> Bool {
            guard let view, let edit = NotesRules.run(.remove, view.string as NSString, range), !edit.asIs
            else { return false }
            make(edit)
            return true
        }

        // MARK: Edits

        /// Make a change the keys or the menu worked out, one step of
        /// Undo. False when there was none. `kept`: what is selected
        /// after, when not what the edit says.
        @discardableResult
        private func make(_ edit: NotesEdit?, selecting kept: NSRange? = nil) -> Bool {
            guard let view, let edit, view.isEditable, !view.hasMarkedText() else { return false }
            editing = true
            defer { editing = false }
            view.breakUndoCoalescing()
            guard view.shouldChangeText(in: edit.range, replacementString: edit.text) else { return true }
            view.textStorage?.replaceCharacters(in: edit.range, with: edit.text)
            view.didChangeText()
            let selection = kept ?? edit.selection
            view.setSelectedRange(selection)
            view.breakUndoCoalescing()
            if kept == nil { typingStyle = edit.next }
            takeLineLook()
            if hasCaret, kept == nil { view.scrollRangeToVisible(selection) }
            placeBar()
            return true
        }

        /// Make the edit `command` is, whatever the view would do.
        func run(_ command: NotesCommand) {
            guard let view else { return }
            make(NotesRules.run(command, view.string as NSString, place(of: command)))
        }

        /// Where `command` is made: at the selection, and what is
        /// written with a file's card selected, under the card.
        private func place(of command: NotesCommand) -> NSRange {
            guard let view else { return NSRange() }
            switch command {
            case .typed, .newline, .lineBreak, .paste:
                return NotesFileCaret.under(view.string as NSString, view.selectedRange())
            default:
                return view.selectedRange()
            }
        }

        /// The same for a key the view has a way with too. False leaves
        /// it to the view: the command does nothing here, or only what
        /// the view does, whose typing is then one Undo as ever.
        private func key(_ command: NotesCommand) -> Bool {
            guard let view, let edit = NotesRules.run(command, view.string as NSString, place(of: command)),
                  !edit.asIs else { return false }
            return make(edit)
        }

        /// `string` typed or put in over the selection: as it is, by
        /// `asIs`, where that leaves the marks right.
        func type(_ string: String, asIs: () -> Void) {
            guard let view else { return }
            if !key(.typed(text: string, style: typingStyle)) {
                editing = true
                asIs()
                editing = false
                typingStyle = nil
                takeLineLook()
            }
            if string == " " { run(.shorthand) }
            let caret = view.selectedRange().location
            if string == "/", caret > 0, NotesRules.slashOpens(view.string as NSString, at: caret - 1) {
                openSlash(at: caret - 1)
            } else {
                followSlash()
            }
        }

        func cutSelection() {
            guard let view else { return }
            let range = view.selectedRange()
            if !remove(range) { view.insertText("", replacementRange: range) }
        }

        func toggle(_ style: NotesInline) {
            guard let view else { return }
            let selection = view.selectedRange()
            if selection.length > 0 {
                run(.toggle(style: style))
            } else {
                var next = typingStyle ?? NotesRules.style(view.string as NSString, at: selection.location)
                next[style].toggle()
                typingStyle = next
            }
        }

        func styled(_ style: NotesInline) -> Bool {
            guard let view else { return false }
            return typingStyle?[style] ?? NotesRules.styled(style, view.string as NSString, view.selectedRange())
        }

        /// ⌘K: the selection's link, or the one the caret is in, or a
        /// new one.
        func link() {
            guard let view else { return }
            let text = view.string as NSString
            var range = view.selectedRange()
            let current = NotesRules.link(text, around: range.location)
            if range.length == 0, let current { range = current.label }
            NotesLinkPrompt.show(url: current?.url ?? "", for: range, in: view) { [weak self, weak view] url in
                guard let self, let view else { return }
                view.window?.makeFirstResponder(view)
                // Notes from elsewhere may have moved it meanwhile.
                guard let url, view.string == text as String else { return }
                if url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.make(NotesRules.run(.link(url: nil), text, range))
                } else if let address = NotesRules.typedAddress(url) {
                    self.make(NotesRules.run(.link(url: address), text, range))
                } else {
                    NSSound.beep()
                }
            }
        }

        /// A tick leaves the caret, and the focus, where they were.
        func tick(line at: Int) {
            guard let view, let edit = NotesRules.run(.tick, view.string as NSString, NSRange(location: at, length: 0))
            else { return }
            make(edit, selecting: view.selectedRange())
            guard !hasCaret else { return }
            // Nobody is typing: written now, an Undo of its own.
            send()
            draft.endSession()
            undo.removeAllActions()
        }

        // MARK: Files

        func take(_ files: NotesFiles) {
            if book.host.canAttach != files.canAttach { view?.updateDragTypeRegistration() }
            book.host = files
        }

        var canAttach: Bool { book.host.canAttach && view?.isEditable == true }
        func row(_ file: NotesFileRef) -> NotesRowLook { book.row(file) }
        func picture(_ file: NotesFileRef) -> NotesPicture? { book.picture(file) }
        func openFile(_ id: String) { book.open(id) }
        var canRemoveFiles: Bool { book.host.remove != nil && view?.isEditable == true }

        /// "Delete" in a file's menu: the file for good, as the Files
        /// page deletes it, so asked first. Its line goes as Backspace
        /// after it takes it, a step of Undo that brings back the line
        /// and not the file.
        func removeFile(_ id: String, line: NSRange) {
            guard let view, let remove = book.host.remove, let file = book.file(id) else { return }
            FileConfirm.delete(name: file.name, on: view.window) { [weak self] in
                guard let self else { return }
                if let view = self.view {
                    // The text may be another by now: the line it was,
                    // or the first that names the file.
                    let text = view.string as NSString
                    let lines = NotesRules.lines(text, in: NSRange(location: 0, length: text.length))
                        .filter { $0.file?.id == id }
                    if let at = lines.first(where: { $0.range == line }) ?? lines.first {
                        self.make(NotesRules.run(.backspace, text, NSRange(location: NSMaxRange(at.range), length: 0)))
                    }
                }
                remove(file)
            }
        }

        /// The line of a file drawn as a picture, at the text's width.
        private func pictureHeight(_ file: NotesFileRef) -> CGFloat? {
            guard let width = view?.textContainer?.size.width, width > 0,
                  let picture = book.picture(file) else { return nil }
            return NotesImages.rowHeight(picture, in: width)
        }

        /// The width the pictures' lines were last laid for.
        private var picturesWidth: CGFloat = 0

        /// A new width: a picture as wide as the text is another height.
        private func fitPictures() {
            guard let view, let width = view.textContainer?.size.width, width != picturesWidth else { return }
            picturesWidth = width
            let text = view.string as NSString
            let lines = NotesRules.lines(text, in: NSRange(location: 0, length: text.length))
            guard lines.contains(where: { $0.file.map(book.isPicture) == true }) else { return }
            restyleAll()
        }

        /// Upload `urls`, one after the other, so that they land in the
        /// order they came in: at the caret, or where they were dropped.
        /// `shrink`: pasted or dropped, so a large picture goes up smaller.
        func addFiles(_ urls: [URL], shrink: Bool, at: Int?) {
            guard let view, canAttach, !urls.isEmpty else { return }
            let text = view.string as NSString
            let place = at.map { NotesRules.caretPlace(text, at: $0) } ?? NSMaxRange(view.selectedRange())
            // Dropped: the caret goes where the file will.
            if at != nil {
                view.window?.makeFirstResponder(view)
                view.setSelectedRange(NSRange(location: place, length: 0))
            }
            uploads.add(urls, at: place, shrink: shrink, to: book.host)
        }

        func dismissUpload(_ id: UUID) { uploads.dismiss(id) }

        func uploadRows() -> [(line: NSRange, uploads: [NotesUpload])] {
            view.map { uploads.rows(in: $0.string as NSString) } ?? []
        }

        // MARK: NotesUploadsField

        var uploadsText: NSString? { view.map { $0.string as NSString } }
        var uploadsSelection: NSRange { view?.selectedRange() ?? NSRange() }
        var isComposing: Bool { view?.hasMarkedText() == true }

        func uploadsChanged() {
            restyleAll()
            changed()
        }

        func land(_ edit: NotesEdit, selecting: NSRange?) { make(edit, selecting: selecting) }

        /// Written now, for the file to leave the ones under the notes.
        func landed() {
            send()
            guard !hasCaret else { return }
            draft.endSession()
            undo.removeAllActions()
        }

        // MARK: The look

        func textStorage(_ storage: NSTextStorage, didProcessEditing mask: NSTextStorageEditActions,
                         range: NSRange, changeInLength delta: Int) {
            guard mask.contains(.editedCharacters) else { return }
            let tail = storage.length - NSMaxRange(range)
            dirty = (min(dirty?.head ?? .max, range.location), min(dirty?.tail ?? .max, tail))
            uploads.edited(range, changeInLength: delta)
            let old = NSRange(location: range.location, length: range.length - delta)
            if let at = slash?.at { slash?.at = NotesUploads.moved(at, from: old, to: range.length) }
        }

        private func restyleAll() {
            dirty = (0, 0)
            restyle()
        }

        /// Lay the look on the lines whose characters changed.
        private func restyle() {
            // Not under an input method, whose underline it would take.
            guard let view, !view.hasMarkedText(), let changed = dirty else { return }
            dirty = nil
            let length = (view.string as NSString).length
            let head = min(changed.head, length)
            guard let storage = view.textStorage else { return }
            picturesWidth = view.textContainer?.size.width ?? 0
            NotesLook.mac.lay(
                over: NSRange(location: head, length: max(0, length - changed.tail - head)), of: storage,
                fileHeight: { [weak self] in self?.pictureHeight($0) })
            uploads.makeRoom(in: storage, rowHeight: NotesRowLook.rowHeight)
            view.needsDisplay = true
            takeLineLook()
        }

        /// Typing, and the caret on an empty line, look as the line.
        private func takeLineLook() {
            guard let view, dirty == nil, !view.hasMarkedText() else { return }
            view.typingAttributes = NotesLook.mac.base(
                view.string as NSString, at: view.selectedRange().location,
                fileHeight: { [weak self] in self?.pictureHeight($0) })
        }

        // MARK: The format bar

        /// The pointer let go of the selection it was dragging out.
        func selectionSettled() { placeBar() }

        private func followBar() {
            if bar != nil { placeBar() }
        }

        private func closeBar() {
            bar?.close()
            bar = nil
        }

        /// Show the bar over the selection's first line, or under its
        /// last when the page has no room above; none on a caret, while
        /// the pointer is still dragging the selection out, or once the
        /// selection has scrolled out of sight.
        private func placeBar() {
            guard let view, let window = view.window, hasCaret, !away, view.isEditable, !view.isSelecting,
                  !view.hasMarkedText(), slash == nil
            else { return closeBar() }
            let selection = view.selectedRange()
            guard selection.length > 0 else { return closeBar() }
            let text = view.string as NSString
            let first = view.firstRect(forCharacterRange: selection, actualRange: nil)
            let last = view.firstRect(
                forCharacterRange: NSRange(location: NSMaxRange(selection) - 1, length: 1), actualRange: nil)
            let seen = window.convertToScreen(view.convert(view.visibleRect, to: nil))
            guard first != .zero, last != .zero, first.maxY > seen.minY, last.minY < seen.maxY else { return closeBar() }
            let sides = window.convertToScreen(view.convert(view.bounds, to: nil))
            // The page's top edge, under whatever bar it scrolls beneath.
            let roof = view.enclosingScrollView.map {
                window.convertToScreen($0.convert($0.bounds, to: nil)).maxY - $0.contentInsets.top
            } ?? window.frame.maxY
            if bar == nil {
                bar = NotesFormatBar(
                    toggle: { [weak self] in self?.toggle($0) }, link: { [weak self] in self?.link() })
                view.enclosingScrollView?.contentView.postsBoundsChangedNotifications = true
            }
            bar?.show(
                on: Set(NotesFormatBar.styles.map(\.style).filter { styled($0) }),
                linked: NotesRules.link(text, around: selection.location) != nil,
                first: first, last: last, sides: sides.minX...sides.maxX, roof: roof, in: window)
        }

        // MARK: The `/` menu

        private struct SlashMenu {
            /// Where the `/` is.
            var at: Int
            var filter: String
            var index: Int
            var panel: NotesSlashPanel
        }

        /// The line types but plain text (a new line is that already, and
        /// Backspace at a line's start makes it so).
        private static let slashTypes = NotesTextView.lineTypes.filter { $0 != .text }

        /// Those, and after them a file.
        private var slashKinds: [NotesLineKind] {
            Self.slashTypes + (canAttach ? [.file] : [])
        }

        private var slashLabels: [String] { slashKinds.map(NotesSlashPanel.label) }

        private func openSlash(at: Int) {
            guard let view else { return }
            closeSlash()
            let panel = NotesSlashPanel { [weak self] index in self?.pickSlash(index) }
            slash = SlashMenu(at: at, filter: "", index: 0, panel: panel)
            panel.show(slashKinds, entries: Array(slashKinds.indices), selected: 0, under: at, in: view)
        }

        /// The text or caret moved: the open menu's filter, or closed.
        private func followSlash() {
            guard var menu = slash, let view, let storage = view.textStorage else { return }
            guard let filter = NotesRules.slashFilter(
                storage.string as NSString, at: menu.at, view.selectedRange())
            else { return closeSlash() }
            guard filter != menu.filter else { return }
            guard let entries = NotesRules.slashMatches(slashLabels, filter: filter) else { return closeSlash() }
            menu.filter = filter
            menu.index = 0
            slash = menu
            menu.panel.show(slashKinds, entries: entries, selected: 0, under: menu.at, in: view)
        }

        private func closeSlash() {
            slash?.panel.close()
            slash = nil
        }

        /// The keys the open menu takes ahead of the text.
        private func slashCommand(_ selector: Selector) -> Bool {
            guard var menu = slash, let view else { return false }
            let entries = NotesRules.slashMatches(slashLabels, filter: menu.filter) ?? []
            switch selector {
            case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveDown(_:)):
                guard !entries.isEmpty else { return true }
                let step = selector == #selector(NSResponder.moveUp(_:)) ? -1 : 1
                menu.index = (menu.index + step + entries.count) % entries.count
                slash = menu
                menu.panel.show(slashKinds, entries: entries, selected: menu.index, under: menu.at, in: view)
                return true
            case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)):
                guard menu.index < entries.count else {
                    closeSlash()
                    return false
                }
                pickSlash(entries[menu.index])
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                closeSlash()
                return true
            default:
                return false
            }
        }

        /// A pick (an index into `slashKinds`): the `/` and the filter
        /// go, and the line takes the type, or files are picked for it.
        /// One step of Undo.
        private func pickSlash(_ entry: Int) {
            guard let menu = slash, let view else { return }
            closeSlash()
            let caret = view.selectedRange().location
            guard caret > menu.at else { return }
            let typed = NSRange(location: menu.at, length: caret - menu.at)
            guard entry < Self.slashTypes.count else {
                make(NotesRules.run(.remove, view.string as NSString, typed))
                return pickFiles()
            }
            undo.beginUndoGrouping()
            make(NotesRules.run(.remove, view.string as NSString, typed))
            run(.setKind(kind: Self.slashTypes[entry]))
            undo.endUndoGrouping()
        }

        private func pickFiles() {
            guard let window = view?.window else { return }
            let panel = NSOpenPanel()
            panel.allowsMultipleSelection = true
            panel.canChooseDirectories = false
            panel.beginSheetModal(for: window) { [weak self] answer in
                if answer == .OK { self?.addFiles(panel.urls, shrink: false, at: nil) }
            }
        }
    }
}

/// What the text view asks of the field.
protocol NotesTextViewOwner: AnyObject {
    func focusChanged(_ has: Bool)
    func tick(line at: Int)
    func type(_ string: String, asIs: () -> Void)
    func cutSelection()
    func toggle(_ style: NotesInline)
    func styled(_ style: NotesInline) -> Bool
    func link()
    func selectionSettled()
    func run(_ command: NotesCommand)
    var canAttach: Bool { get }
    func addFiles(_ urls: [URL], shrink: Bool, at: Int?)
    func row(_ file: NotesFileRef) -> NotesRowLook
    func picture(_ file: NotesFileRef) -> NotesPicture?
    func openFile(_ id: String)
    /// Whether a file's menu offers "Delete".
    var canRemoveFiles: Bool { get }
    func removeFile(_ id: String, line: NSRange)
    func uploadRows() -> [(line: NSRange, uploads: [NotesUpload])]
    func dismissUpload(_ id: UUID)
    func fileEndChanged()
}

/// The text view: tells when it takes and gives up the caret, draws the
/// bullets, numbers, boxes and files, ticks a box under a click, selects
/// a file under one and opens its menu (Download, Delete) under its "…"
/// or a right click, opens a link under a ⌘ / ⌥-click, copies and pastes Markdown,
/// takes files pasted and dropped, and answers the
/// Format menu and the format bar.
final class NotesTextView: NSTextView {
    weak var notes: NotesTextViewOwner?
    /// An arrow key is stepping over marks.
    private(set) var isStepping = false
    /// The pointer is down in the text, dragging a selection out.
    private(set) var isSelecting = false
    /// The start of the check line whose box is under the pointer.
    private var hoveredCheck: Int?
    /// The start of the line of the file's card or picture under the
    /// pointer, and of the one whose menu is open: its "…" shows.
    private var hoveredFile: Int?
    private var menuFile: Int?

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became {
            hasKeyboard = true
            notes?.focusChanged(true)
        }
        followFileCaret()
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            hasKeyboard = false
            notes?.focusChanged(false)
        }
        followFileCaret()
        return resigned
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        let asIs = { super.insertText(string, replacementRange: replacementRange) }
        let typed = string as? String ?? (string as? NSAttributedString)?.string ?? ""
        let here = replacementRange.location == NSNotFound || replacementRange == selectedRange()
        // An input method's text is already in place.
        guard here, !typed.isEmpty, !hasMarkedText(), let notes else { return asIs() }
        notes.type(typed, asIs: asIs)
    }

    // MARK: A file's card

    /// The file's card on `line` is selected: the caret is on it, or a
    /// selection takes it in. Only while the notes have the keyboard.
    private func isSelected(_ line: NSRange) -> Bool {
        guard hasKeyboard else { return false }
        let selection = selectedRange()
        if selection.length > 0 {
            return selection.location < NSMaxRange(line) && NSMaxRange(selection) > line.location
        }
        return NSLocationInRange(selection.location, NSRange(location: line.location, length: line.length + 1))
            && !NotesFileCaret.isEnd(string as NSString, at: selection.location)
    }

    /// The caret is after the file that ends the notes, and the notes
    /// have the keyboard: it is drawn on a line under the card, which
    /// the text does not have.
    private var isAtFileEnd: Bool {
        let selection = selectedRange()
        return hasKeyboard && selection.length == 0
            && NotesFileCaret.isEnd(string as NSString, at: selection.location)
    }

    /// The room that caret's line takes under the text.
    var endCaretRoom: CGFloat { isAtFileEnd ? Self.endCaretGap + NotesLook.lineHeight : 0 }

    private static let endCaretGap: CGFloat = 4

    private var endCaretRect: NSRect? {
        guard isAtFileEnd, let layoutManager, let textContainer else { return nil }
        let foot = layoutManager.usedRect(for: textContainer).maxY + textContainerOrigin.y
        let uploads = notes?.uploadRows().filter { NSMaxRange($0.line) == (string as NSString).length }
            .reduce(0) { $0 + $1.uploads.count } ?? 0
        return NSRect(x: textContainerOrigin.x, y: foot + CGFloat(uploads) * NotesRowLook.rowHeight + Self.endCaretGap,
                      width: 1, height: NotesLook.lineHeight)
    }

    /// The notes have the keyboard. Kept here: while the view becomes
    /// or resigns first responder the window still names the other.
    private var hasKeyboard = false
    /// The drawn caret is in the lit half of its blink.
    private var endCaretOn = true
    private var endCaretBlink: Timer?
    /// What `followFileCaret` last found: a card selected or the place
    /// after the last one, and nothing to draw again when neither.
    private var fileCaret = (onCard: false, atEnd: false)
    /// The caret's own colour, kept while it is not shown.
    private var caretColor: NSColor?

    /// The selection or the keyboard moved: on a file's card, and after
    /// the one that ends the notes, the view's own caret is not shown,
    /// and the cards are drawn again.
    private func followFileCaret() {
        let text = string as NSString
        let selection = selectedRange()
        let focused = hasKeyboard
        let onLine = selection.length == 0 && NotesRules.line(text, at: selection.location).kind == .file
        let atEnd = focused && onLine && NotesFileCaret.isEnd(text, at: selection.location)
        let onCard = focused && (selection.length > 0 || onLine) && !atEnd
        // No caret on a file's line, either way.
        if onLine {
            if caretColor == nil { caretColor = insertionPointColor }
            insertionPointColor = .clear
        } else if let color = caretColor {
            insertionPointColor = color
            caretColor = nil
        }
        if onCard || atEnd || fileCaret.onCard || fileCaret.atEnd { needsDisplay = true }
        if atEnd != fileCaret.atEnd {
            endCaretBlink?.invalidate()
            endCaretBlink = nil
            endCaretOn = true
            if atEnd {
                endCaretBlink = Timer.scheduledTimer(withTimeInterval: 0.55, repeats: true) { [weak self] _ in
                    guard let self else { return }
                    self.endCaretOn.toggle()
                    if let rect = self.endCaretRect { self.setNeedsDisplay(rect.insetBy(dx: -1, dy: -1)) }
                }
            }
        } else if atEnd {
            endCaretOn = true
        }
        let moved = atEnd != fileCaret.atEnd
        fileCaret = (onCard, atEnd)
        if moved { notes?.fileEndChanged() }
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        followFileCaret()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            endCaretBlink?.invalidate()
            endCaretBlink = nil
        }
    }

    // MARK: Arrow keys

    /// One character along by what is seen: the marks passed are no
    /// step. Text without any is the view's own.
    private func step(forward: Bool, _ asIs: () -> Void) {
        let text = string as NSString
        let selection = selectedRange()
        guard selection.length == 0, !hasMarkedText(), hasMarks(around: selection.location) else { return asIs() }
        var to = NotesRules.step(text, from: selection.location, forward: forward)
        // A file is stepped onto and off whole (`NotesFileCaret.place`):
        // onto its end going on, past it to the line before going back.
        let placed = NotesFileCaret.place(text, at: to)
        if placed != to { to = forward ? placed : to - 1 }
        setSelectedRange(NSRange(location: to, length: 0))
        scrollRangeToVisible(selectedRange())
    }

    /// Whether the line at `at`, or one beside it, has marks.
    private func hasMarks(around at: Int) -> Bool {
        guard let textStorage else { return false }
        let text = string as NSString
        let line = NotesRules.lineRange(text, at: at)
        let start = NotesRules.lineRange(text, at: line.location - 1).location
        let end = NSMaxRange(NotesRules.lineRange(text, at: NSMaxRange(line) + 1))
        var any = false
        textStorage.enumerateAttribute(
            .notesConcealed, in: NSRange(location: start, length: end - start)
        ) { hidden, _, stop in
            if hidden != nil { any = true; stop.pointee = true }
        }
        return any
    }

    /// The end of the selection that stays, and the selection it was
    /// last extended to: any other selection starts afresh.
    private var anchor: (at: Int, made: NSRange)?

    private func extend(forward: Bool, _ asIs: () -> Void) {
        let selection = selectedRange()
        guard !hasMarkedText(), hasMarks(around: forward ? NSMaxRange(selection) : selection.location) else { return asIs() }
        let fixed = anchor.flatMap { $0.made == selection ? $0.at : nil }
            ?? (forward ? selection.location : NSMaxRange(selection))
        let moving = fixed == selection.location ? NSMaxRange(selection) : selection.location
        let to = NotesRules.stepEnd(string as NSString, from: moving, forward: forward)
        setSelectedRange(NSRange(location: min(fixed, to), length: abs(to - fixed)))
        anchor = (fixed, selectedRange())
        scrollRangeToVisible(NSRange(location: to, length: 0))
    }

    /// Move by words, and on as long as none has been passed: marks
    /// count as words of their own to the view.
    private func pass(forward: Bool, extending: Bool = false, _ move: () -> Void) {
        guard !isStepping else { return move() }
        // A file is one step.
        let selection = selectedRange()
        if NotesRules.line(string as NSString, at: forward ? NSMaxRange(selection) : selection.location).kind == .file {
            return extending ? extend(forward: forward, move) : step(forward: forward, move)
        }
        isStepping = true
        var way = 0
        while true {
            let before = selectedRange()
            move()
            let after = selectedRange()
            // The end that moved, when only one did.
            let from: Int, to: Int
            if before.location == after.location { (from, to) = (NSMaxRange(before), NSMaxRange(after)) }
            else if NSMaxRange(before) == NSMaxRange(after) || before.length == 0 && after.length == 0 {
                (from, to) = (before.location, after.location)
            } else { break }
            // Always on in one direction, so this ends.
            guard from != to, way == 0 || (to > from) == (way > 0) else { break }
            way = to - from
            guard isNoWord(NSRange(location: min(from, to), length: abs(way))) else { break }
        }
        isStepping = false
        // Where the caret may stand.
        if selectedRange().length == 0 { setSelectedRange(selectedRange()) }
    }

    /// Only marks, and blanks beside them.
    private func isNoWord(_ range: NSRange) -> Bool {
        guard let textStorage, range.length > 0, NSMaxRange(range) <= textStorage.length else { return false }
        var marks = false, seen = false
        // A file is something passed.
        textStorage.enumerateAttribute(.notesFile, in: range) { file, _, _ in if file != nil { seen = true } }
        textStorage.enumerateAttribute(.notesConcealed, in: range) { hidden, part, _ in
            if hidden != nil { marks = true } else if !textStorage.attributedSubstring(from: part).string
                .trimmingCharacters(in: .whitespaces).isEmpty { seen = true }
        }
        return marks && !seen
    }

    override func moveLeft(_ sender: Any?) { step(forward: false) { super.moveLeft(sender) } }
    override func moveBackward(_ sender: Any?) { step(forward: false) { super.moveBackward(sender) } }
    override func moveRight(_ sender: Any?) { step(forward: true) { super.moveRight(sender) } }
    override func moveForward(_ sender: Any?) { step(forward: true) { super.moveForward(sender) } }
    override func moveLeftAndModifySelection(_ sender: Any?) { extend(forward: false) { super.moveLeftAndModifySelection(sender) } }
    override func moveRightAndModifySelection(_ sender: Any?) { extend(forward: true) { super.moveRightAndModifySelection(sender) } }
    override func moveBackwardAndModifySelection(_ sender: Any?) { extend(forward: false) { super.moveBackwardAndModifySelection(sender) } }
    override func moveForwardAndModifySelection(_ sender: Any?) { extend(forward: true) { super.moveForwardAndModifySelection(sender) } }
    override func moveWordLeft(_ sender: Any?) { pass(forward: false) { super.moveWordLeft(sender) } }
    override func moveWordLeftAndModifySelection(_ sender: Any?) { pass(forward: false, extending: true) { super.moveWordLeftAndModifySelection(sender) } }
    override func moveWordRight(_ sender: Any?) { pass(forward: true) { super.moveWordRight(sender) } }
    override func moveWordRightAndModifySelection(_ sender: Any?) { pass(forward: true, extending: true) { super.moveWordRightAndModifySelection(sender) } }
    override func moveWordBackward(_ sender: Any?) { pass(forward: false) { super.moveWordBackward(sender) } }
    override func moveWordBackwardAndModifySelection(_ sender: Any?) { pass(forward: false, extending: true) { super.moveWordBackwardAndModifySelection(sender) } }
    override func moveWordForward(_ sender: Any?) { pass(forward: true) { super.moveWordForward(sender) } }
    override func moveWordForwardAndModifySelection(_ sender: Any?) { pass(forward: true, extending: true) { super.moveWordForwardAndModifySelection(sender) } }

    // MARK: Copy and paste

    override func copy(_ sender: Any?) {
        guard selectedRange().length > 0 else { return }
        let text = string as NSString
        write(NotesRules.markdown(text, in: selectedRange()), to: .general)
    }

    override func cut(_ sender: Any?) {
        guard selectedRange().length > 0, isEditable else { return }
        copy(sender)
        breakUndoCoalescing()
        notes?.cutSelection()
    }

    /// The Markdown as the text, and as HTML beside it when there is
    /// formatting in it, for an app that takes formatted text.
    func write(_ markdown: String, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        pasteboard.setString(markdown, forType: .string)
        if NotesRules.isFormatted(markdown) { pasteboard.setString(NotesRules.html(markdown), forType: .html) }
    }

    override func paste(_ sender: Any?) { paste(from: .general) }

    /// The pasteboard's text is Markdown as it stands. An address over
    /// a selection links it.
    func paste(from pasteboard: NSPasteboard) {
        if notes?.canAttach == true, NotesFiles.has(pasteboard) {
            notes?.addFiles(NotesFiles.read(pasteboard), shrink: true, at: nil)
            return
        }
        guard isEditable, let pasted = pasteboard.string(forType: .string) else { return }
        notes?.run(.paste(text: pasted))
    }

    // MARK: Files dropped

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        super.acceptableDragTypes + (notes?.canAttach == true ? [.fileURL, .png, .tiff] : [])
    }

    private func dropsFiles(_ drag: NSDraggingInfo) -> Bool {
        notes?.canAttach == true && drag.draggingSource as? NSTextView !== self && NotesFiles.has(drag.draggingPasteboard)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let theirs = super.draggingEntered(sender)
        return dropsFiles(sender) ? .copy : theirs
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let theirs = super.draggingUpdated(sender)
        return dropsFiles(sender) ? .copy : theirs
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dropsFiles(sender) || super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard dropsFiles(sender) else { return super.performDragOperation(sender) }
        let files = NotesFiles.read(sender.draggingPasteboard)
        notes?.addFiles(files, shrink: true, at: characterIndexForInsertion(at: convert(sender.draggingLocation, from: nil)))
        return !files.isEmpty
    }

    // MARK: Markers

    /// The list markers of the lines in `rect`.
    private func markers(in rect: NSRect) -> [NotesMarker] {
        guard let layout = layoutManager as? NotesLayoutManager, let container = textContainer else { return [] }
        let near = rect.insetBy(dx: 0, dy: -8).offsetBy(dx: -textContainerOrigin.x, dy: -textContainerOrigin.y)
        return layout.markers(.mac, forGlyphRange: layout.glyphRange(forBoundingRect: near, in: container))
    }

    private func box(_ m: NotesMarker) -> NSRect {
        m.box(side: CheckMetrics.side, beside: NotesLook.mac.body)
            .offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
    }

    /// The files' rows in `rect`, the uploads' among them.
    func fileRows(in rect: NSRect) -> [(
        row: NSRect, look: NotesRowLook, file: NotesFileRef?, upload: UUID?, line: NSRange?, picture: NotesPicture?
    )] {
        guard let notes, let layout = layoutManager as? NotesLayoutManager, let container = textContainer else { return [] }
        let origin = textContainerOrigin
        let near = rect.insetBy(dx: 0, dy: -8).offsetBy(dx: -origin.x, dy: -origin.y)
        let files = layout.files(.mac, forGlyphRange: layout.glyphRange(forBoundingRect: near, in: container)).map {
            (row: $0.rect.offsetBy(dx: origin.x, dy: origin.y), look: notes.row($0.file), file: Optional($0.file),
             upload: UUID?.none, line: Optional($0.line.range), picture: notes.picture($0.file))
        }
        let uploads = notes.uploadRows().flatMap { line, uploads in
            let top = layout.foot(of: line, least: NotesLook.lineHeight) + origin.y
            return uploads.enumerated().map { i, upload in
                (row: NSRect(x: origin.x, y: top + CGFloat(i) * NotesRowLook.rowHeight,
                             width: container.size.width, height: NotesRowLook.rowHeight),
                 look: NotesRowLook(upload), file: NotesFileRef?.none, upload: Optional(upload.id),
                 line: NSRange?.none, picture: NotesPicture?.none)
            }
        }
        return (files + uploads).filter { $0.row.intersects(rect) }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        for file in fileRows(in: dirtyRect) {
            let selected = file.line.map(isSelected) ?? false
            let menu = file.line.map { $0.location == hoveredFile || $0.location == menuFile } ?? false
            if let picture = file.picture {
                picture.draw(in: file.row, selected: selected, menu: menu)
            } else {
                file.look.draw(in: file.row, selected: selected, menu: menu)
            }
        }
        if let caret = endCaretRect, endCaretOn, caret.intersects(dirtyRect) {
            NSColor.textPrimary.setFill()
            caret.fill()
        }
        for m in markers(in: dirtyRect) {
            guard case .check(let done) = m.line.kind else {
                m.draw(.mac, at: textContainerOrigin)
                continue
            }
            // `ItemCheckArt` draws y-up; this view is flipped.
            let rect = box(m)
            NSGraphicsContext.saveGraphicsState()
            let flip = NSAffineTransform()
            flip.translateX(by: 0, yBy: rect.midY)
            flip.scaleX(by: 1, yBy: -1)
            flip.translateX(by: 0, yBy: -rect.midY)
            flip.concat()
            ItemCheckArt.drawRowBox(done ? .done : .todo, hovered: hoveredCheck == m.line.range.location, in: rect)
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    /// The check line whose box (a little outset, to be easy to hit)
    /// is at `point`.
    func check(at point: NSPoint) -> Int? {
        markers(in: NSRect(x: 0, y: point.y, width: bounds.width, height: 1)).first {
            guard case .check = $0.line.kind else { return false }
            return box($0).insetBy(dx: -4, dy: -4).contains(point)
        }?.line.range.location
    }

    // MARK: The pointer

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self && $0.userInfo?["notes"] != nil }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self, userInfo: ["notes": true]))
    }

    private func hover(_ line: Int?) {
        guard line != hoveredCheck else { return }
        hoveredCheck = line
        needsDisplay = true
    }

    private func hover(file line: Int?) {
        guard line != hoveredFile else { return }
        hoveredFile = line
        needsDisplay = true
    }

    /// The cursor over what is drawn here and is no text: a hand on a
    /// box, a cross or a "…", an arrow on the rest of a card or picture.
    private func cursor(at point: NSPoint) -> NSCursor? {
        if check(at: point) != nil || button(at: point) != nil { return .pointingHand }
        return file(at: point) == nil ? nil : .arrow
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        hover(check(at: point))
        hover(file: file(at: point)?.line.location)
        // Over a box or a file the text view is not asked: it would set
        // its I-beam first, and the two cursors flicker in turn.
        guard let cursor = cursor(at: point) else { return super.mouseMoved(with: event) }
        cursor.set()
    }

    /// The same for the text view's other way of setting its I-beam.
    override func cursorUpdate(with event: NSEvent) {
        guard let cursor = cursor(at: convert(event.locationInWindow, from: nil)) else {
            return super.cursorUpdate(with: event)
        }
        cursor.set()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        hover(nil)
        hover(file: nil)
    }

    private enum FileButton: Equatable {
        case dismiss(UUID)
    }

    /// The failed upload whose cross is at `point`.
    private func button(at point: NSPoint) -> FileButton? {
        for (row, look, _, upload, _, _) in fileRows(in: NSRect(x: 0, y: point.y, width: bounds.width, height: 1)) {
            if let upload, look.dismisses, look.crossRect(in: row).contains(point) { return .dismiss(upload) }
        }
        return nil
    }

    /// The file the doc has whose card or picture is at `point`: its
    /// line, and where its "…" is.
    func file(at point: NSPoint) -> (id: String, line: NSRange, menu: NSRect)? {
        for row in fileRows(in: NSRect(x: 0, y: point.y, width: bounds.width, height: 1)) {
            guard let file = row.file, let line = row.line else { continue }
            if let picture = row.picture {
                if NotesImages.rect(picture, in: row.row).contains(point) {
                    return (file.id, line, picture.menuRect(in: row.row))
                }
            } else if row.look.opens, row.look.cardRect(in: row.row).contains(point) {
                return (file.id, line, row.look.menuRect(in: row.row))
            }
        }
        return nil
    }

    /// The menu of a file's card or picture: under its "…", and under
    /// a right click anywhere on it. "Delete" only where the notes are
    /// edited.
    func fileMenu(_ id: String, line: NSRange) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(FileMenuItem(String(localized: "Download")) { [weak self] in self?.notes?.openFile(id) })
        if notes?.canRemoveFiles == true {
            menu.addItem(FileMenuItem(String(localized: "Delete")) { [weak self] in
                self?.notes?.removeFile(id, line: line)
            })
        }
        return menu
    }

    /// A menu line that runs a closure.
    private final class FileMenuItem: NSMenuItem {
        private let run: () -> Void

        init(_ title: String, run: @escaping () -> Void) {
            self.run = run
            super.init(title: title, action: #selector(fire(_:)), keyEquivalent: "")
            target = self
        }

        @available(*, unavailable)
        required init(coder: NSCoder) { fatalError("not built from a nib") }

        @objc private func fire(_ sender: Any?) { run() }
    }

    /// A card or picture is selected whole: the caret goes after it,
    /// or before the one that ends the notes, after which is a place
    /// of its own.
    private func select(file line: NSRange) {
        window?.makeFirstResponder(self)
        let after = NSMaxRange(line)
        let end = NotesFileCaret.isEnd(string as NSString, at: after)
        setSelectedRange(NSRange(location: end ? line.location : after, length: 0))
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let file = file(at: convert(event.locationInWindow, from: nil)) else { return super.menu(for: event) }
        select(file: file.line)
        return fileMenu(file.id, line: file.line)
    }

    /// Whether the press that began on `button` is let go on it.
    private func isClick(on button: FileButton) -> Bool {
        while let event = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            guard event.type == .leftMouseUp else { continue }
            return self.button(at: convert(event.locationInWindow, from: nil)) == button
        }
        return false
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let button = button(at: point) {
            guard isClick(on: button) else { return }
            switch button {
            case .dismiss(let id): notes?.dismissUpload(id)
            }
            return
        }
        if let line = check(at: point) {
            notes?.tick(line: line)
            return
        }
        // A press on a card or a picture selects it and saves nothing;
        // one on its "…" opens its menu, which stays lit meanwhile.
        if let file = file(at: point) {
            select(file: file.line)
            guard file.menu.contains(point) else { return }
            menuFile = file.line.location
            needsDisplay = true
            fileMenu(file.id, line: file.line)
                .popUp(positioning: nil, at: NSPoint(x: file.menu.minX, y: file.menu.maxY + 4), in: self)
            menuFile = nil
            needsDisplay = true
            return
        }
        if !event.modifierFlags.intersection([.command, .option]).isEmpty, let url = link(at: point) {
            NSWorkspace.shared.open(url)
            return
        }
        // The text view's own loop: back here once the pointer is up.
        isSelecting = true
        super.mouseDown(with: event)
        isSelecting = false
        notes?.selectionSettled()
    }

    private func link(at point: NSPoint) -> URL? {
        let at = characterIndexForInsertion(at: point)
        for span in NotesRules.line(string as NSString, at: at).spans {
            if case .link(let url) = span.style, span.range.location <= at, NSMaxRange(span.range) >= at,
               let address = NotesRules.address(url) {
                return URL(string: address)
            }
        }
        return nil
    }

    // MARK: The Format menu

    @objc func notesBold(_ sender: Any?) { toggle(.bold) }
    @objc func notesItalic(_ sender: Any?) { toggle(.italic) }
    @objc func notesStrike(_ sender: Any?) { toggle(.strike) }
    @objc func notesHighlight(_ sender: Any?) { toggle(.highlight) }
    @objc func notesCode(_ sender: Any?) { toggle(.code) }
    @objc func notesLink(_ sender: Any?) { notes?.link() }

    private func toggle(_ style: NotesInline) { notes?.toggle(style) }

    /// The line types the Format menu offers, and the `/` menu all but
    /// text; a menu item's tag is its place here.
    static let lineTypes: [NotesLineKind] = [
        .heading(1), .heading(2), .heading(3), .bullet, .number(1), .check(false), .text,
    ]

    @objc func notesLineType(_ sender: NSMenuItem) {
        notes?.run(.setKind(kind: Self.lineTypes[sender.tag]))
    }

    private static let styles: [Selector: NotesInline] = [
        #selector(notesBold(_:)): .bold, #selector(notesItalic(_:)): .italic,
        #selector(notesStrike(_:)): .strike, #selector(notesHighlight(_:)): .highlight,
        #selector(notesCode(_:)): .code,
    ]

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let text = string as NSString
        if let action = item.action, let style = Self.styles[action] {
            item.state = notes?.styled(style) == true ? .on : .off
            return isEditable
        }
        if item.action == #selector(notesLineType(_:)) {
            let kind = NotesRules.line(text, at: selectedRange().location).kind
            item.state = kind.isSame(as: Self.lineTypes[item.tag]) ? .on : .off
            return isEditable
        }
        if item.action == #selector(notesLink(_:)) { return isEditable }
        // The view itself takes only text.
        if item.action == #selector(paste(_:)), notes?.canAttach == true, NotesFiles.has(.general) { return true }
        return super.validateMenuItem(item)
    }
}
