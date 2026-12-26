// The text view the notes are typed in (spec/notes-plan.md §4, "iOS"):
// the Markdown itself, drawn formatted (`NotesLook`) with its marks
// never shown. What a key does to it is the core's (`NotesRules`), by
// what is seen; what the view would do of a key by itself is left to it.
// It scrolls with the page it stands in, at the height of its text.
//
// Our own edits are made with `replace(_:withText:)`, so that each is a
// step of the view's Undo; a change to the text storage would lose the
// history before it. Text being composed (an input method's) is left
// alone, and looked at as one piece of typing once it is done.

import MonoplanCore
import MonoplanMacKit
import MonoplanNotes
import UIKit

extension NotesLook {
    /// In the body text style as it stands (Dynamic Type), in the
    /// page's own colours.
    static func page() -> NotesLook {
        let metrics = UIFontMetrics(forTextStyle: .body)
        return NotesLook(
            body: .preferredFont(forTextStyle: .body),
            colors: Colors(
                text: .label, muted: .secondaryLabel, marker: .secondaryLabel, link: .tintColor,
                linkLine: .tintColor.withAlphaComponent(0.4), highlight: token(.highlight), codeGround: token(.surface2)),
            lineSpacing: 3, gap: 6, markerWidth: metrics.scaledValue(for: 24), checkWidth: metrics.scaledValue(for: 28),
            fileHeight: metrics.scaledValue(for: 56))
    }

    /// The side of a box: a little under an item row's, the lines
    /// here being closer.
    static var checkSide: CGFloat { UIFontMetrics(forTextStyle: .body).scaledValue(for: 18) }

    private static func token(_ token: ColorToken) -> UIColor {
        UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? token.dark : token.light
            return UIColor(red: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
                           blue: CGFloat(hex & 0xff) / 255, alpha: token.alpha)
        }
    }
}

/// What the text view tells the field it is in.
@MainActor
protocol NotesTextViewOwner: AnyObject {
    /// The text is another, by the person's hand.
    func notesChanged()
    func notesFocusChanged(_ has: Bool)
    /// A box was ticked with the caret elsewhere.
    func notesTicked()
    /// A file's line was put in, to be written now.
    func notesLanded()
    /// Pick files for where the caret is.
    func notesPick(_ source: AttachSource)
}

final class NotesTextView: UITextView, UITextViewDelegate, NSTextStorageDelegate, NotesUploadsField {
    weak var owner: NotesTextViewOwner?
    private var look = NotesLook.page()
    private let marks = NotesPageLayoutManager()
    private lazy var bar = NotesBar(view: self)
    private let tap = UITapGestureRecognizer()

    /// An edit of ours is being made: the caret goes where it says.
    private var making = false
    /// The view is making the edit of a key we were asked about.
    private var native = false
    private var placing = false
    /// The style picked at the caret (bold with nothing selected), or
    /// that goes on there, for what is typed next.
    private var typing: (style: NotesStyle, at: Int)?
    /// The characters changed since the look was last laid on, as
    /// distances from the start and from the end.
    private var dirty: (head: Int, tail: Int)?
    /// Text is, or a moment ago was, being composed.
    private var composing = false
    /// The notes as they last were with nothing composed.
    private var settled: (text: NSString, selection: NSRange) = ("", NSRange())
    /// An edit made when the delegate was asked of it. Should the key
    /// arrive all the same, it is made already.
    private var answered: String?
    /// An arrow key of a hardware keyboard is down.
    private var arrowDown = false
    private var showCaret = false
    private var observers: [NSObjectProtocol] = []
    private let book: NotesFileBook
    private let uploads = NotesUploads()
    /// Off the page: nothing is put in any more.
    var isGone = false
    private var rowViews: [NotesFileRowView] = []
    /// The files whose names are drawn, by row; nil for an upload.
    private var rowFiles: [String?] = []
    /// The lines of those files, by row; nil for an upload.
    private var rowLines: [NSRange?] = []
    /// Files were just put in: the page is to show them.
    private var showUploads = false

    init(notes: String, files: NotesFiles) {
        book = NotesFileBook(host: files)
        // TextKit 1, built by hand, for the marks of no width.
        let storage = NSTextStorage()
        storage.addLayoutManager(marks)
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        marks.addTextContainer(container)
        super.init(frame: .zero, textContainer: container)
        marks.look = look
        isScrollEnabled = false
        backgroundColor = .clear
        textContainerInset = .zero
        font = look.body
        // They would rewrite marks as they are typed, and space them.
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        writingToolsBehavior = .limited
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        accessibilityLabel = String(localized: "Notes")
        storage.delegate = self
        delegate = self
        inputAccessoryView = bar
        tap.addTarget(self, action: #selector(tapped))
        addGestureRecognizer(tap)
        uploads.field = self
        book.changed = { [weak self] in self?.setNeedsLayout() }
        // A picture came, or is a card after all: its line is another
        // height.
        book.relaid = { [weak self] in
            self?.dirty = (0, 0)
            self?.changed()
        }
        observe()
        show(notes)
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: NotesTextView, _) in
            view.look = .page()
            view.marks.look = view.look
            view.dirty = (0, 0)
            view.changed()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not from a nib") }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    private func observe() {
        let center = NotificationCenter.default
        for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] news in
                MainActor.assumeIsolated {
                    guard let self, let undo = self.undoManager, news.object as? UndoManager === undo,
                          self.dirty != nil else { return }
                    self.typing = nil
                    self.place()
                    self.changed()
                    self.owner?.notesChanged()
                }
            })
        }
        observers.append(center.addObserver(
            forName: UIResponder.keyboardDidShowNotification, object: nil, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isFirstResponder else { return }
                self.showCaret = true
                self.scrollToCaret()
            }
        })
    }

    private var characters: NSString { textStorage.string as NSString }

    var isComposing: Bool { composing || markedTextRange != nil }

    /// An Undo or Redo is being made; the notification follows it.
    private var undoing: Bool { undoManager.map { $0.isUndoing || $0.isRedoing } ?? false }

    /// Put `notes` in the view, the selection carried through the
    /// change. The Undo history was of the text replaced.
    func show(_ notes: String) {
        let old = textStorage.string, selection = selectedRange
        making = true
        uploads.carry({ NotesDraft.caret($0, from: old, to: notes) }) { text = notes }
        dirty = (0, 0)
        restyle()
        if !old.isEmpty {
            let start = NotesDraft.caret(selection.location, from: old, to: notes)
            let end = NotesDraft.caret(NSMaxRange(selection), from: old, to: notes)
            selectedRange = NSRange(location: start, length: max(0, end - start))
        }
        making = false
        undoManager?.removeAllActions(withTarget: self)
        undoManager?.removeAllActions(withTarget: textStorage)
        typing = nil
        composing = false
        place()
        changed()
    }

    // MARK: Keys

    override func insertText(_ string: String) {
        if markedTextRange != nil {
            super.insertText(string)
            return settleSoon()
        }
        settle()
        if answered == string {
            answered = nil
            return
        }
        // Tab nests a list line.
        if string == "\t", let edit = NotesRules.run(.indent, characters, selectedRange) { return make(edit) }
        let command: NotesCommand = string == "\n" ? .newline : .typed(text: string, style: style(at: selectedRange))
        // With a file's card selected it goes under the card.
        if let edit = NotesRules.run(command, characters, NotesFileCaret.under(characters, selectedRange)), !edit.asIs {
            make(edit)
        } else {
            leave { super.insertText(string) }
        }
        // `[] ` at a line's start becomes a box.
        if string == " ", markedTextRange == nil { run(.shorthand) }
    }

    override func deleteBackward() {
        if markedTextRange != nil {
            super.deleteBackward()
            return settleSoon()
        }
        settle()
        if answered == "" {
            answered = nil
            return
        }
        if removeCard(forward: false) { return }
        let selection = selectedRange
        guard let edit = NotesRules.run(.backspace, characters, selection) else { return }
        if edit.asIs, NSMaxRange(edit.range) == NSMaxRange(selection) {
            leave { super.deleteBackward() }
        } else {
            make(edit)
        }
    }

    /// Asked of what passes through neither: autocorrection, dictation,
    /// a word deleted by holding the key, Delete on a keyboard.
    func textView(_ view: UITextView, shouldChangeTextIn range: NSRange, replacementText new: String) -> Bool {
        // Undo asks too, of the very characters it puts back: made into
        // an edit of ours, it would undo something else.
        if making || native || undoing || markedTextRange != nil { return true }
        settle()
        let text = characters, selection = selectedRange
        guard NSMaxRange(range) <= text.length else { return true }
        let command: NotesCommand
        var over = range
        if new.isEmpty {
            guard range.length > 0 else { return true }
            let one = selection.length == 0
                && text.rangeOfComposedCharacterSequence(at: range.location).length >= range.length
            if one, NSMaxRange(range) == selection.location {
                (command, over) = (.backspace, selection)
            } else if one, range.location == selection.location {
                (command, over) = (.deleteForward, selection)
            } else {
                command = .remove
            }
        } else if new == "\n" {
            command = .newline
        } else if new.contains("\n") {
            command = .paste(text: new)
        } else {
            command = .typed(text: new, style: range == selection ? style(at: range) : nil)
        }
        // A file's card is taken out whole by either key, and what is
        // written with one selected goes under it.
        switch command {
        case .backspace: if removeCard(forward: false) { return false }
        case .deleteForward: if removeCard(forward: true) { return false }
        case .remove: break
        default: if range == selection { over = NotesFileCaret.under(text, selection) }
        }
        guard let edit = NotesRules.run(command, text, over) else { return false }
        if edit.asIs, edit.range == range { return true }
        make(edit)
        answered = new
        DispatchQueue.main.async { [weak self] in self?.answered = nil }
        return false
    }

    /// Backspace or Delete with the caret on a file's line. On a card
    /// either takes the card out, whichever side of it the caret is
    /// kept on. After the file that ends the notes nothing is selected:
    /// Backspace goes back onto the card, and there is nothing on for
    /// Delete. False when the caret is on no file's line.
    private func removeCard(forward: Bool) -> Bool {
        let text = characters, selection = selectedRange
        guard selection.length == 0 else { return false }
        let line = NotesRules.line(text, at: selection.location)
        guard line.kind == .file else { return false }
        if NotesFileCaret.isEnd(text, at: selection.location) {
            if !forward { selectedRange = NSRange(location: line.range.location, length: 0) }
            return true
        }
        let before = selection.location == line.range.location
        if let edit = NotesRules.run(before ? .deleteForward : .backspace, text, selection) { make(edit) }
        return true
    }

    private func style(at selection: NSRange) -> NotesStyle? {
        guard let typing, selection.length == 0, selection.location == typing.at else { return nil }
        return typing.style
    }

    /// The view's own way with a key.
    private func leave(_ key: () -> Void) {
        native = true
        key()
        native = false
        if markedTextRange != nil { composing = true }
        edited()
    }

    // MARK: Edits

    /// Make the edit `command` is, if it is one.
    func run(_ command: NotesCommand) {
        guard isEditable else { return }
        // What is being composed is taken as it stands.
        if markedTextRange != nil { unmarkText() }
        settle()
        if let edit = NotesRules.run(command, characters, selectedRange) { make(edit) }
    }

    private func make(_ edit: NotesEdit, selecting kept: NSRange? = nil) {
        let selection = kept ?? edit.selection
        put(edit.text, at: edit.range, selecting: selection)
        typing = edit.next.map { ($0, selection.location) }
        edited()
    }

    private func put(_ new: String, at range: NSRange, selecting selection: NSRange) {
        guard let start = position(from: beginningOfDocument, offset: range.location),
              let end = position(from: start, offset: range.length),
              let target = textRange(from: start, to: end) else { return }
        making = true
        replace(target, withText: new)
        restyle()
        if selectedRange != selection { selectedRange = selection }
        making = false
    }

    /// After an edit, whoever made it.
    private func edited() {
        showCaret = isFirstResponder
        changed()
        owner?.notesChanged()
        uploads.landWaiting()
    }

    /// The text or its look is another.
    private func changed() {
        restyle()
        takeLineLook()
        remember()
        bar.follow()
        takeFoot()
        invalidateIntrinsicContentSize()
        setNeedsLayout()
        DispatchQueue.main.async { [weak self] in self?.scrollToCaret() }
    }

    /// The room under the text: the uploads under the last line, and
    /// the caret's line after a file that ends the notes.
    private func takeFoot() {
        let foot = CGFloat(uploads.countAtEnd(of: characters)) * look.fileHeight + endCaretRoom
        guard textContainerInset.bottom != foot else { return }
        textContainerInset.bottom = foot
        invalidateIntrinsicContentSize()
    }

    func textViewDidChange(_ view: UITextView) {
        guard !making, !native, !undoing else { return }
        if markedTextRange != nil {
            composing = true
            showCaret = true
            invalidateIntrinsicContentSize()
            owner?.notesChanged()
        } else if composing {
            settleSoon()
        } else {
            edited()
        }
    }

    // MARK: Styles and links

    func toggle(_ style: NotesInline) {
        if markedTextRange != nil { unmarkText() }
        settle()
        let selection = selectedRange
        guard selection.length == 0 else { return run(.toggle(style: style)) }
        var next = self.style(at: selection) ?? NotesRules.style(characters, at: selection.location)
        next[style].toggle()
        typing = (next, selection.location)
        bar.follow()
    }

    func styled(_ style: NotesInline) -> Bool {
        self.style(at: selectedRange)?[style] ?? NotesRules.styled(style, characters, selectedRange)
    }

    var lineKind: NotesLineKind { NotesRules.line(characters, at: selectedRange.location).kind }

    /// The selection's link, or the one the caret is in, or a new one:
    /// asked for in an alert, an empty address unlinking.
    func link() {
        if markedTextRange != nil { unmarkText() }
        settle()
        let text = NSString(string: textStorage.string)
        var range = selectedRange
        let current = NotesRules.link(text, around: range.location)
        if range.length == 0, let current { range = current.label }
        let alert = UIAlertController(title: String(localized: "Link"), message: nil, preferredStyle: .alert)
        alert.addTextField { field in
            field.text = current?.url
            field.placeholder = String(localized: "Paste or type a link")
            field.keyboardType = .URL
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
            field.clearButtonMode = .always
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel) { [weak self] _ in
            _ = self?.becomeFirstResponder()
        })
        let done = UIAlertAction(title: String(localized: "Done"), style: .default) { [weak self, weak alert] _ in
            guard let self else { return }
            _ = self.becomeFirstResponder()
            // Notes from elsewhere may have moved it meanwhile.
            guard let typed = alert?.textFields?.first?.text, self.characters.isEqual(to: text as String) else { return }
            let blank = typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let address = NotesRules.typedAddress(typed)
            guard blank || address != nil,
                  let edit = NotesRules.run(.link(url: blank ? nil : address), text, range) else { return }
            self.make(edit)
        }
        alert.addAction(done)
        alert.preferredAction = done
        var top = window?.rootViewController
        while let next = top?.presentedViewController { top = next }
        top?.present(alert, animated: true)
    }

    // MARK: Composing

    override func unmarkText() {
        super.unmarkText()
        settleSoon()
    }

    private func remember() {
        guard markedTextRange == nil, !composing else { return }
        settled = (NSString(string: textStorage.string), selectedRange)
    }

    private func settleSoon() {
        DispatchQueue.main.async { [weak self] in self?.settle() }
    }

    /// What was composed is in: made again as if typed at once, and put
    /// right where that comes out otherwise (a space composed at the
    /// end of bold belongs outside its marks).
    private func settle() {
        guard composing, markedTextRange == nil else { return }
        composing = false
        let old = settled.text, at = settled.selection, now = NSString(string: textStorage.string)
        let tail = old.length - NSMaxRange(at)
        guard now != old, now.length >= at.location + tail,
              now.substring(to: at.location) == old.substring(to: at.location),
              now.substring(from: now.length - tail) == old.substring(from: NSMaxRange(at))
        else { return edited() }
        var typed = now.substring(with: NSRange(location: at.location, length: now.length - tail - at.location))
        var commands: [NotesCommand] = []
        let newline = typed.hasSuffix("\n")
        if newline { typed.removeLast() }
        if !typed.isEmpty { commands.append(.typed(text: typed, style: style(at: at))) }
        if newline { commands.append(.newline) }
        if commands.isEmpty { commands.append(.remove) }
        var text = old, selection = at, next: NotesStyle?
        for command in commands {
            guard let edit = NotesRules.run(command, text, selection) else { continue }
            text = edit.applied(to: text as String) as NSString
            selection = edit.selection
            next = edit.next
        }
        if !text.isEqual(to: now as String) {
            // Only what differs, no character of two units split.
            var head = 0, end = 0
            let most = min(text.length, now.length)
            while head < most, text.character(at: head) == now.character(at: head) { head += 1 }
            if head > 0, UTF16.isLeadSurrogate(now.character(at: head - 1)) { head -= 1 }
            while end < most - head,
                  text.character(at: text.length - 1 - end) == now.character(at: now.length - 1 - end) { end += 1 }
            if end > 0, UTF16.isTrailSurrogate(now.character(at: now.length - end)) { end -= 1 }
            put(text.substring(with: NSRange(location: head, length: text.length - end - head)),
                at: NSRange(location: head, length: now.length - end - head), selecting: selection)
        }
        typing = next.map { ($0, selection.location) }
        edited()
    }

    // MARK: The caret

    func textViewDidChangeSelection(_ view: UITextView) {
        if markedTextRange != nil { composing = true }
        defer { followFileCaret() }
        guard !making, !native, !placing, !composing, !undoing else { return }
        place()
        if let typing, selectedRange != NSRange(location: typing.at, length: 0) { self.typing = nil }
        takeLineLook()
        remember()
        bar.follow()
    }

    /// Where the caret may stand. UIKit tells of a selection only once
    /// it is made, so it is moved after.
    private func place() {
        let asked = selectedRange
        var place = NotesRules.selection(characters, for: asked)
        // An arrow key that went only over marks would be put back for
        // ever: on past the next character that is seen.
        let before = settled.selection
        if arrowDown, place.length == 0, before == place, asked.location != place.location {
            place.location = NotesRules.step(characters, from: place.location, forward: asked.location > place.location)
        }
        // A file's card is selected whole: the caret stands after it
        // (`NotesFileCaret.place`). An arrow key going back from there
        // would be put back for ever too: on to the line before.
        if place.length == 0 {
            let card = NotesFileCaret.place(characters, at: place.location)
            if card != place.location {
                place.location = arrowDown && before == NSRange(location: card, length: 0) ? place.location - 1 : card
            }
        }
        guard place != asked else { return }
        placing = true
        selectedRange = place
        placing = false
    }

    /// The page scrolled so that the caret shows over the keyboard,
    /// after an edit: a text view that doesn't scroll sees to none of it.
    private func scrollToCaret() {
        guard showCaret, isFirstResponder, let end = selectedTextRange?.end, let page else { return }
        showCaret = false
        let caret = caretRect(for: end)
        guard caret.minY.isFinite else { return }
        page.scrollRectToVisible(convert(caret.insetBy(dx: 0, dy: -12), to: page), animated: false)
    }

    private var page: UIScrollView? {
        var above = superview
        while let view = above, !(view is UIScrollView) { above = view.superview }
        return above as? UIScrollView
    }

    /// A file's card is selected whole and has no caret: on its line
    /// the caret has no size. After the file that ends the notes it is
    /// on a line under the card, which the text does not have
    /// (`endCaretRoom`).
    override func caretRect(for position: UITextPosition) -> CGRect {
        let rect = super.caretRect(for: position)
        let at = offset(from: beginningOfDocument, to: position)
        guard NotesRules.line(characters, at: at).kind == .file else { return rect }
        if NotesFileCaret.isEnd(characters, at: at) {
            let uploads = CGFloat(self.uploads.countAtEnd(of: characters)) * look.fileHeight
            return CGRect(x: textContainerInset.left, y: rect.maxY + uploads + Self.endCaretGap,
                          width: rect.width, height: look.body.lineHeight)
        }
        return CGRect(x: rect.minX, y: rect.midY, width: 0, height: 0)
    }

    private static let endCaretGap: CGFloat = 4

    /// The room of that line under the text, while the caret is there.
    private var endCaretRoom: CGFloat {
        let selection = selectedRange
        guard isFirstResponder, selection.length == 0, NotesFileCaret.isEnd(characters, at: selection.location)
        else { return 0 }
        return Self.endCaretGap + look.body.lineHeight
    }

    /// The selection or the keyboard moved: the cards it is on are
    /// outlined, and the caret's line after the last one has its room.
    private func followFileCaret() {
        let selection = selectedRange, text = characters
        for (view, line) in zip(rowViews, rowLines) {
            guard isFirstResponder, let line else {
                view.isSelected = false
                continue
            }
            if selection.length > 0 {
                view.isSelected = selection.location < NSMaxRange(line) && NSMaxRange(selection) > line.location
            } else {
                view.isSelected = NSLocationInRange(selection.location, NSRange(location: line.location, length: line.length + 1))
                    && !NotesFileCaret.isEnd(text, at: selection.location)
            }
        }
        takeFoot()
    }

    override func layoutSubviews() {
        let height = bounds.height
        super.layoutSubviews()
        fitPictures()
        placeRows()
        // The page has grown with the text only now.
        if height != laidHeight {
            laidHeight = height
            showCaret = isFirstResponder
            DispatchQueue.main.async { [weak self] in
                self?.scrollToCaret()
                self?.scrollToUploads()
            }
        }
    }

    private var laidHeight: CGFloat = 0
    /// The width the pictures' lines were last laid for.
    private var picturesWidth: CGFloat = 0

    /// The line of a file drawn as a picture, at the text's width.
    private func pictureHeight(_ file: NotesFileRef) -> CGFloat? {
        let width = textContainer.size.width
        guard width > 0, let picture = book.picture(file) else { return nil }
        return NotesImages.rowHeight(picture, in: width)
    }

    /// A new width: a picture as wide as the text is another height.
    private func fitPictures() {
        let width = textContainer.size.width
        guard width != picturesWidth, markedTextRange == nil else { return }
        picturesWidth = width
        let lines = NotesRules.lines(characters, in: NSRange(location: 0, length: characters.length))
        guard lines.contains(where: { $0.file.map(book.isPicture) == true }) else { return }
        dirty = (0, 0)
        restyle()
        takeFoot()
        invalidateIntrinsicContentSize()
    }

    func textViewDidBeginEditing(_ view: UITextView) {
        followFileCaret()
        bar.follow()
        owner?.notesFocusChanged(true)
    }

    func textViewDidEndEditing(_ view: UITextView) {
        arrowDown = false
        typing = nil
        settle()
        uploads.landWaiting()
        followFileCaret()
        owner?.notesFocusChanged(false)
    }

    // MARK: A hardware keyboard

    override var keyCommands: [UIKeyCommand]? {
        guard isEditable else { return super.keyCommands }
        func command(_ title: String?, _ input: String, _ flags: UIKeyModifierFlags, _ action: Selector) -> UIKeyCommand {
            let command = UIKeyCommand(input: input, modifierFlags: flags, action: action)
            command.wantsPriorityOverSystemBehavior = true
            if let title { command.discoverabilityTitle = title }
            return command
        }
        return (super.keyCommands ?? []) + [
            command(String(localized: "Bold"), "b", .command, #selector(keyBold)),
            command(String(localized: "Italic"), "i", .command, #selector(keyItalic)),
            command(String(localized: "Strikethrough"), "x", [.command, .shift], #selector(keyStrike)),
            command(String(localized: "Highlight"), "h", [.command, .shift], #selector(keyHighlight)),
            command(String(localized: "Code"), "e", .command, #selector(keyCode)),
            command(String(localized: "Link"), "k", .command, #selector(keyLink)),
            command(String(localized: "Outdent"), "\t", .shift, #selector(keyOutdent)),
            command(nil, "\r", .shift, #selector(keyLineBreak)),
        ]
    }

    @objc private func keyBold() { toggle(.bold) }
    @objc private func keyItalic() { toggle(.italic) }
    @objc private func keyStrike() { toggle(.strike) }
    @objc private func keyHighlight() { toggle(.highlight) }
    @objc private func keyCode() { toggle(.code) }
    @objc private func keyLink() { link() }
    @objc private func keyOutdent() { run(.outdent) }
    @objc private func keyLineBreak() { run(.lineBreak) }

    private static let arrows: Set<UIKeyboardHIDUsage> = [
        .keyboardLeftArrow, .keyboardRightArrow, .keyboardUpArrow, .keyboardDownArrow,
    ]

    private func hasArrow(_ presses: Set<UIPress>) -> Bool {
        presses.contains { $0.key.map { Self.arrows.contains($0.keyCode) } ?? false }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if hasArrow(presses) { arrowDown = true }
        super.pressesBegan(presses, with: event)
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        super.pressesEnded(presses, with: event)
        if hasArrow(presses) { arrowDown = false }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        super.pressesCancelled(presses, with: event)
        arrowDown = false
    }

    // MARK: Copy and paste

    override func copy(_ sender: Any?) {
        guard selectedRange.length > 0 else { return }
        Self.write(NotesRules.markdown(characters, in: selectedRange), to: .general)
    }

    override func cut(_ sender: Any?) {
        guard selectedRange.length > 0, isEditable else { return }
        copy(sender)
        run(.remove)
    }

    /// The Markdown as the text, and as HTML beside it when there is
    /// formatting in it, for an app that takes formatted text.
    static func write(_ markdown: String, to pasteboard: UIPasteboard) {
        var item: [String: Any] = ["public.utf8-plain-text": markdown]
        if NotesRules.isFormatted(markdown) { item["public.html"] = NotesRules.html(markdown) }
        pasteboard.setItems([item])
    }

    /// The pasteboard's text is Markdown as it stands. An address over
    /// a selection links it.
    override func paste(_ sender: Any?) {
        if canAttach, NotesPasteboard.hasFiles(.general) {
            return NotesPasteboard.read(.general) { [weak self] in self?.addFiles($0, shrink: true) }
        }
        guard isEditable, let pasted = UIPasteboard.general.string else { return }
        run(.paste(text: pasted))
    }

    /// The view itself takes only text.
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), canAttach, NotesPasteboard.hasFiles(.general) { return true }
        return super.canPerformAction(action, withSender: sender)
    }

    // MARK: Files

    var canAttach: Bool { isEditable && book.host.canAttach }

    func take(_ files: NotesFiles) {
        let could = book.host.canAttach
        book.host = files
        if could != files.canAttach { bar.follow() }
    }

    /// The notes were changed elsewhere: so may a file have been.
    func askFilesAgain() { book.askAgain() }

    /// Upload `urls` to under the caret's line. `shrink`: pasted, or
    /// picked from the photo library, so a large picture goes up smaller.
    func addFiles(_ urls: [URL], shrink: Bool) {
        guard canAttach, !urls.isEmpty else { return }
        showUploads = true
        uploads.add(urls, at: NSMaxRange(selectedRange), shrink: shrink, to: book.host)
    }

    func pickFiles(_ source: AttachSource) { owner?.notesPick(source) }

    var uploadsText: NSString? { isGone || !isEditable ? nil : characters }
    var uploadsSelection: NSRange { selectedRange }

    func uploadsChanged() {
        dirty = (0, 0)
        changed()
    }

    func land(_ edit: NotesEdit, selecting: NSRange?) { make(edit, selecting: selecting) }

    func landed() { owner?.notesLanded() }

    /// Put a row over each file's line, and one under it for each upload.
    private func placeRows() {
        var shown: [(
            rect: CGRect, look: NotesRowLook, file: String?, id: String, end: NotesFileRowView.End,
            picture: NotesPicture?
        )] = []
        var lines: [NSRange?] = []
        let inset = textContainerInset
        var any = false
        textStorage.enumerateAttribute(.notesFile, in: NSRange(location: 0, length: textStorage.length)) { file, _, stop in
            if file != nil { (any, stop.pointee) = (true, true) }
        }
        if any {
            for row in marks.files(look, forGlyphRange: marks.glyphRange(for: textContainer)) {
                let look = book.row(row.file), id = row.file.id
                // A picture that is drawn is one whatever its name says.
                let picture = book.picture(row.file)
                let isMedia = picture != nil || AttachmentFiles.mediaKind(name: look.name) != nil
                let removes = canRemoveFiles
                shown.append((row.rect, look, id, id, !look.opens ? .none : .menu { [weak self] in
                    self?.fileMenu(id, media: isMedia, removes: removes) ?? UIMenu()
                }, picture))
                lines.append(row.line.range)
            }
        }
        for (line, under) in uploads.rows(in: characters) {
            let top = marks.foot(of: line, least: self.look.body.lineHeight)
            for (i, upload) in under.enumerated() {
                let rect = CGRect(x: 0, y: top + CGFloat(i) * self.look.fileHeight,
                                  width: textContainer.size.width, height: self.look.fileHeight)
                shown.append((rect, NotesRowLook(upload), nil, upload.id.uuidString, upload.error == nil ? .none : .dismiss { [weak self] in
                    self?.uploads.dismiss(upload.id)
                }, nil))
                lines.append(nil)
            }
        }
        while rowViews.count > shown.count { rowViews.removeLast().removeFromSuperview() }
        while rowViews.count < shown.count {
            let row = NotesFileRowView()
            row.tapped = { [weak self, weak row] in
                guard let self, let row, let at = self.rowViews.firstIndex(where: { $0 === row }),
                      at < self.rowLines.count, let line = self.rowLines[at] else { return }
                self.select(file: line)
            }
            addSubview(row)
            rowViews.append(row)
        }
        for (view, row) in zip(rowViews, shown) {
            view.frame = row.rect.offsetBy(dx: inset.left, dy: inset.top)
            view.show(row.look, id: row.id, end: row.end, picture: row.picture)
        }
        rowFiles = shown.map(\.file)
        rowLines = lines
        followFileCaret()
        // The rows are no elements of their own in a text view.
        let removes = canRemoveFiles
        accessibilityCustomActions = shown.flatMap { row -> [UIAccessibilityCustomAction] in
            if let id = row.file, row.look.opens {
                let save = UIAccessibilityCustomAction(name: String(localized: "Save \(row.look.name)")) { [weak self] _ in
                    self?.book.open(id)
                    return true
                }
                guard removes else { return [save] }
                return [save, UIAccessibilityCustomAction(name: String(localized: "Delete \(row.look.name)")) {
                    [weak self] _ in
                    self?.removeFile(id)
                    return true
                }]
            }
            guard case .dismiss(let dismiss) = row.end else { return [] }
            return [UIAccessibilityCustomAction(name: String(localized: "Dismiss \(row.look.name)")) { _ in
                dismiss()
                return true
            }]
        }
    }

    /// The page scrolled to the files just put in, once it has grown.
    private func scrollToUploads() {
        guard showUploads, let page else { return }
        showUploads = false
        let rects = zip(rowViews, rowFiles).filter { $1 == nil }.map(\.0.frame)
        guard let first = rects.first else { return }
        page.scrollRectToVisible(convert(rects.dropFirst().reduce(first) { $0.union($1) }, to: page), animated: true)
    }

    /// A file's menu offers "Delete": the notes are edited, and the
    /// page has a way to.
    private var canRemoveFiles: Bool { isEditable && book.host.remove != nil }

    /// A card or picture is selected whole: the caret goes after it,
    /// or before the one that ends the notes, after which is a place
    /// of its own.
    private func select(file line: NSRange) {
        _ = becomeFirstResponder()
        let after = NSMaxRange(line)
        selectedRange = NSRange(location: NotesFileCaret.isEnd(characters, at: after) ? line.location : after, length: 0)
    }

    /// The menu of a file held: save it, a picture or a film to Photos
    /// or to Files, and delete it.
    private func fileMenu(_ id: String, media: Bool, removes: Bool) -> UIMenu {
        var actions: [UIAction] = []
        if media {
            actions.append(UIAction(
                title: String(localized: "Save to Photos"), image: UIImage(systemName: "photo.on.rectangle")
            ) { [weak self] _ in self?.book.open(id) })
        }
        actions.append(UIAction(
            title: String(localized: "Save to Files"), image: UIImage(systemName: "square.and.arrow.down")
        ) { [weak self] _ in self?.book.open(id, asking: media) })
        if removes {
            actions.append(UIAction(
                title: String(localized: "Delete"), image: UIImage(systemName: "trash"), attributes: .destructive
            ) { [weak self] _ in self?.removeFile(id) })
        }
        return UIMenu(children: actions)
    }

    /// "Delete" in a file's menu: the file for good, the bytes with
    /// it, so asked first. Its line goes as Backspace after it takes
    /// it, and is written at once.
    private func removeFile(_ id: String) {
        guard let remove = book.host.remove, let file = book.file(id) else { return }
        let alert = UIAlertController(
            title: String(localized: "Delete this file for good?"),
            message: String(localized: "It is removed from every device and cannot be restored."),
            preferredStyle: .actionSheet)
        alert.addAction(UIAlertAction(title: String(localized: "Delete"), style: .destructive) { [weak self] _ in
            if let self, self.isEditable {
                if self.markedTextRange != nil { self.unmarkText() }
                self.settle()
                // The text may be another by now: the first line that
                // names the file.
                let text = self.characters
                let line = NotesRules.lines(text, in: NSRange(location: 0, length: text.length))
                    .first { $0.file?.id == id }
                if let line, let edit = NotesRules.run(
                    .backspace, text, NSRange(location: NSMaxRange(line.range), length: 0)) {
                    self.make(edit)
                    self.owner?.notesLanded()
                }
            }
            remove(file)
        })
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        // On an iPad the sheet hangs from the file.
        let from = zip(rowViews, rowFiles).first { $1 == id }?.0 ?? self
        alert.popoverPresentationController?.sourceView = from
        alert.popoverPresentationController?.sourceRect = from.bounds
        var top = window?.rootViewController
        while let next = top?.presentedViewController { top = next }
        top?.present(alert, animated: true)
    }

    // MARK: Taps

    /// The check line whose box, with room for a finger, is at `point`.
    func check(at point: CGPoint) -> Int? {
        guard isEditable, textStorage.length > 0 else { return nil }
        let glyphs = marks.glyphRange(for: textContainer)
        return marks.markers(look, forGlyphRange: glyphs).first {
            guard case .check = $0.line.kind else { return false }
            let box = $0.box(side: NotesLook.checkSide, beside: look.body)
            return CGRect(x: box.minX - 12, y: $0.column.minY - 2, width: box.width + 18, height: $0.column.height + 4)
                .contains(point)
        }?.line.range.location
    }

    /// The address of the link at `point`.
    func address(at point: CGPoint) -> URL? {
        guard textStorage.length > 0 else { return nil }
        let glyph = marks.glyphIndex(for: point, in: textContainer)
        guard marks.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer)
            .insetBy(dx: -4, dy: -4).contains(point) else { return nil }
        let at = marks.characterIndexForGlyph(at: glyph)
        for span in NotesRules.line(characters, at: at).spans {
            if case .link(let url) = span.style, NSLocationInRange(at, span.range) {
                return NotesRules.address(url).flatMap(URL.init(string:))
            }
        }
        return nil
    }

    /// A touch on a box is no other gesture's, and one on a row's
    /// button is the button's. One on the card of a file the doc has
    /// is the card's (a tap selects it, a hold opens its menu), though
    /// the page still scrolls under it. With the caret out, a
    /// tap on a link opens it; with it in, it is a place in the text.
    override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        let point = gesture.location(in: self)
        if rowViews.contains(where: { $0.hasButton(at: convert(point, to: $0)) }) { return false }
        if rowViews.contains(where: { $0.hasMenu(at: convert(point, to: $0)) }) {
            return gesture === panGestureRecognizer
        }
        let box = check(at: point) != nil
        let link = !box && !isFirstResponder && gesture is UITapGestureRecognizer && address(at: point) != nil
        if gesture === tap { return box || link }
        return box || link ? false : super.gestureRecognizerShouldBegin(gesture)
    }

    @objc private func tapped() {
        let point = tap.location(in: self)
        if let at = check(at: point) {
            tick(line: at)
        } else if let url = address(at: point) {
            UIApplication.shared.open(url)
        }
    }

    /// A tick leaves the caret, and the keyboard, as they were.
    func tick(line at: Int) {
        guard markedTextRange == nil else { return }
        settle()
        guard let edit = NotesRules.run(.tick, characters, NSRange(location: at, length: 0)) else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        make(edit, selecting: selectedRange)
        if !isFirstResponder { owner?.notesTicked() }
    }

    // MARK: The look

    func textStorage(_ storage: NSTextStorage, didProcessEditing mask: NSTextStorage.EditActions,
                     range: NSRange, changeInLength delta: Int) {
        guard mask.contains(.editedCharacters) else { return }
        let tail = storage.length - NSMaxRange(range)
        dirty = (min(dirty?.head ?? .max, range.location), min(dirty?.tail ?? .max, tail))
        uploads.edited(range, changeInLength: delta)
    }

    /// Lay the look on the lines whose characters changed.
    private func restyle() {
        // Not under an input method, whose underline it would take.
        guard markedTextRange == nil, let changed = dirty else { return }
        dirty = nil
        let length = textStorage.length, head = min(changed.head, length)
        picturesWidth = textContainer.size.width
        look.lay(
            over: NSRange(location: head, length: max(0, length - changed.tail - head)), of: textStorage,
            fileHeight: { [weak self] in self?.pictureHeight($0) })
        uploads.makeRoom(in: textStorage, rowHeight: look.fileHeight)
        marks.invalidateDisplay(forCharacterRange: NSRange(location: 0, length: length))
    }

    /// Typing, and the caret on an empty line, look as the line.
    private func takeLineLook() {
        guard dirty == nil, markedTextRange == nil else { return }
        typingAttributes = look.base(
            characters, at: selectedRange.location, fileHeight: { [weak self] in self?.pictureHeight($0) })
    }
}

/// Draws the bullets, numbers and boxes under the text.
private final class NotesPageLayoutManager: NotesLayoutManager {
    var look: NotesLook?

    override func drawBackground(forGlyphRange glyphs: NSRange, at origin: CGPoint) {
        super.drawBackground(forGlyphRange: glyphs, at: origin)
        guard let look else { return }
        for marker in markers(look, forGlyphRange: glyphs) {
            guard case .check(let done) = marker.line.kind else {
                marker.draw(look, at: origin)
                continue
            }
            let box = marker.box(side: NotesLook.checkSide, beside: look.body).offsetBy(dx: origin.x, dy: origin.y)
            Self.drawBox(done, in: box)
        }
    }

    /// `ItemCheckbox`, drawn here.
    private static func drawBox(_ done: Bool, in box: CGRect) {
        let radius = box.width * ItemCheckbox.radius, line = ItemCheckbox.border
        if done {
            UIColor.tintColor.setFill()
            UIBezierPath(roundedRect: box, cornerRadius: radius).fill()
            let mark = UIBezierPath(cgPath: CheckGlyph(cancelled: false).path(in: box).cgPath)
            mark.lineWidth = box.width / 8
            mark.lineCapStyle = .round
            mark.lineJoinStyle = .round
            UIColor.white.setStroke()
            mark.stroke()
        } else {
            let path = UIBezierPath(roundedRect: box.insetBy(dx: line / 2, dy: line / 2), cornerRadius: radius - line / 2)
            path.lineWidth = line
            UIColor.tertiaryLabel.setStroke()
            path.stroke()
        }
    }
}
