import AppKit
import MonoplanCore
import MonoplanMacKit
import MonoplanNotes
import SwiftUI
import XCTest
@testable import MonoplanMac

/// The item panel's notes field in a window that is never shown: it
/// stands at the height of its text (two lines at the least), writes what was typed after a
/// pause, and takes notes changed elsewhere only over nothing unsent.
final class NotesFieldTests: XCTestCase {
    private final class Model: ObservableObject {
        @Published var notes: String
        var writes: [NotesWrite] = []
        /// What a write answers with: the notes as it left them.
        var answer: (NotesWrite) -> String? = { $0.text }
        @Published var locked = false
        @Published var isOpen = true
        @Published var own: [ItemFile] = []
        /// Files other items own.
        var others: [String: ItemFile] = [:]
        var finds: [String] = []
        /// Uploads asked for, and how each is answered.
        var attaches: [(url: URL, done: (Result<NotesFileRef, Error>) -> Void)] = []
        var opened: [String] = []
        var removed: [String] = []
        /// The bytes a picture's fetch answers with; one with none is
        /// never answered.
        var pictures: [String: Data] = [:]
        var fetched: [String] = []
        init(notes: String) { self.notes = notes }

        var files: NotesFiles {
            NotesFiles(
                own: own, canAttach: true,
                find: { [unowned self] id, done in
                    finds.append(id)
                    done(.success(others[id]))
                },
                attach: { [unowned self] in attaches.append(($0, $2)) },
                attachFailed: { _ in },
                open: { [unowned self] file, _ in opened.append(file.id) },
                image: { [unowned self] file, done in
                    fetched.append(file.id)
                    if let bytes = pictures[file.id] { done(.success(bytes)) }
                },
                remove: { [unowned self] file in removed.append(file.id) },
                says: engineErrorMessage)
        }
    }

    private struct Host: View {
        @ObservedObject var model: Model
        var body: some View {
            if model.isOpen {
                NotesField(notes: model.notes, locked: model.locked, files: model.files) { write, _, done in
                    model.writes.append(write)
                    done(model.answer(write))
                }
                .frame(width: 200)
            }
        }
    }

    private func pump(_ seconds: TimeInterval = 0.2) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func find(_ view: NSView) -> NotesTextView? {
        if let text = view as? NotesTextView { return text }
        return view.subviews.lazy.compactMap(find).first
    }

    private func mount(_ model: Model) -> (NSWindow, NSHostingView<Host>, NotesTextView) {
        let hosting = NSHostingView(rootView: Host(model: model))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 400), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        pump()
        return (window, hosting, find(hosting)!)
    }

    func testItStandsAtTheHeightOfItsText() {
        let model = Model(notes: "one line")
        let (window, hosting, text) = mount(model)
        let line = NotesLook.lineHeight
        XCTAssertEqual(text.frame.height, 2 * line, "one line stands at the least height")
        XCTAssertEqual(text.frame.width, 200)

        _ = window.makeFirstResponder(text)
        text.insertText("\ntwo\nthree, which is long enough that it has to wrap at this width", replacementRange: text.selectedRange())
        pump()
        hosting.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(text.frame.height, line * 4)
    }

    func testTypingIsWrittenAfterAPauseFromTheNotesAsTheyWere() {
        let model = Model(notes: "milk")
        let (window, _, text) = mount(model)
        _ = window.makeFirstResponder(text)
        text.setSelectedRange(NSRange(location: 4, length: 0))
        text.insertText(", eggs", replacementRange: text.selectedRange())
        pump(0.3)
        XCTAssertEqual(model.writes, [], "not while the typing may go on")
        pump(1.0)
        XCTAssertEqual(model.writes.map(\.base), ["milk"])
        XCTAssertEqual(model.writes.map(\.text), ["milk, eggs"])

        // The next write goes from what the engine has had.
        text.insertText("!", replacementRange: text.selectedRange())
        _ = window.makeFirstResponder(nil)
        XCTAssertEqual(model.writes.last?.base, "milk, eggs")
        XCTAssertEqual(model.writes.last?.text, "milk, eggs!")
        // The caret left in between: another stretch, another Undo.
        text.insertText("?", replacementRange: text.selectedRange())
        pump(1.2)
        XCTAssertEqual(model.writes.count, 3)
        XCTAssertNotEqual(model.writes[2].session, model.writes[1].session)
        XCTAssertEqual(model.writes[1].session, model.writes[0].session)
    }

    func testNotesChangedElsewhereAreShownOnlyOverNothingUnsent() {
        let model = Model(notes: "milk")
        let (window, _, text) = mount(model)
        _ = window.makeFirstResponder(text)
        text.setSelectedRange(NSRange(location: 4, length: 0))

        model.notes = "oat milk"
        pump()
        XCTAssertEqual(text.string, "oat milk")
        XCTAssertEqual(text.selectedRange().location, 8, "the caret is carried along")

        // Unsent typing is not replaced; the write merges, and its
        // answer is what is shown.
        text.insertText("!", replacementRange: text.selectedRange())
        model.notes = "oat milk today"
        pump()
        XCTAssertEqual(text.string, "oat milk!")
        model.answer = { _ in "oat milk! today" }
        pump(1.0)
        XCTAssertEqual(model.writes.last?.base, "oat milk")
        XCTAssertEqual(text.string, "oat milk! today")
        XCTAssertEqual(model.writes.count, 1)
    }

    func testAnEmptiedFieldWritesAndKeepsALine() {
        let model = Model(notes: "gone soon")
        let (window, _, text) = mount(model)
        _ = window.makeFirstResponder(text)
        text.selectAll(nil)
        text.insertText("", replacementRange: text.selectedRange())
        _ = window.makeFirstResponder(nil)
        pump()
        XCTAssertEqual(model.writes.map(\.text), [""])
        XCTAssertGreaterThan(text.frame.height, 10)
    }

    // MARK: Markdown

    private func press(_ text: NotesTextView, _ selector: Selector) { text.doCommand(by: selector) }

    private func type(_ text: NotesTextView, _ string: String) {
        for c in string {
            if c == "\n" { press(text, #selector(NSResponder.insertNewline(_:))) } else {
                text.insertText(String(c), replacementRange: NSRange(location: NSNotFound, length: 0))
            }
        }
    }

    private func edited(_ notes: String, at caret: Int? = nil) -> (NSWindow, NotesTextView) {
        let (window, _, text) = mount(Model(notes: notes))
        _ = window.makeFirstResponder(text)
        text.setSelectedRange(NSRange(location: caret ?? notes.utf16.count, length: 0))
        return (window, text)
    }

    /// What is drawn: the text without the marks that have no width.
    private func shown(_ text: NotesTextView) -> String {
        let storage = text.textStorage!
        var out = ""
        storage.enumerateAttribute(.notesConcealed, in: NSRange(location: 0, length: storage.length)) { hidden, range, _ in
            if hidden == nil { out += (storage.string as NSString).substring(with: range) }
        }
        return out
    }

    private func x(_ text: NotesTextView, _ at: Int) -> CGFloat {
        let layout = text.layoutManager!
        layout.ensureLayout(for: text.textContainer!)
        return layout.location(forGlyphAt: layout.glyphIndexForCharacter(at: at)).x
    }

    func testMarksNeverShow() {
        let (_, text) = edited("# Top\na **b** c [d](https://x.y)\n- [ ] ", at: 0)
        for at in [0, 10, 12, 20, text.string.utf16.count] {
            text.setSelectedRange(NSRange(location: at, length: 0))
            XCTAssertEqual(shown(text), "Top\na b c d\n")
        }
        XCTAssertEqual(x(text, 8), x(text, 10), accuracy: 0.01, "nor take any width")
        XCTAssertEqual(text.selectedRange().location, text.string.utf16.count)
        XCTAssertGreaterThan(text.frame.height, 50, "an empty box at the end has its line")
    }

    func testArrowKeysStepOverMarks() {
        let (_, text) = edited("a **b** c\n## d", at: 0)
        var seen: [Int] = []
        for _ in 0..<7 {
            press(text, #selector(NSResponder.moveRight(_:)))
            seen.append(text.selectedRange().location)
        }
        XCTAssertEqual(seen, [1, 2, 5, 8, 9, 13, 14], "one press a character")
        seen = []
        for _ in 0..<7 {
            press(text, #selector(NSResponder.moveLeft(_:)))
            seen.append(text.selectedRange().location)
        }
        XCTAssertEqual(seen, [13, 9, 8, 5, 2, 1, 0])
        for _ in 0..<3 { press(text, #selector(NSResponder.moveRightAndModifySelection(_:))) }
        XCTAssertEqual(NotesRules.markdown(text.string as NSString, in: text.selectedRange()), "a **b**")
        for _ in 0..<2 { press(text, #selector(NSResponder.moveLeftAndModifySelection(_:))) }
        XCTAssertEqual(NotesRules.markdown(text.string as NSString, in: text.selectedRange()), "a")
    }

    func testBoldIsTypedAndDeleted() {
        let (_, text) = edited("")
        type(text, "a ")
        text.notesBold(nil)
        type(text, "big one")
        XCTAssertEqual(text.string, "a **big one**")
        text.notesBold(nil)
        type(text, " x")
        XCTAssertEqual(text.string, "a **big one** x")
        XCTAssertEqual(shown(text), "a big one x")
        for _ in 0..<6 { press(text, #selector(NSResponder.deleteBackward(_:))) }
        XCTAssertEqual(text.string, "a **big**")
        pump()
        press(text, #selector(NSResponder.deleteWordBackward(_:)))
        XCTAssertEqual(text.string, "a ")
        text.undoManager?.undo()
        XCTAssertEqual(text.string, "a **big**")
    }

    func testWordKeysPassMarks() {
        let (_, text) = edited("one **two** `three` four", at: 0)
        var seen: [String] = []
        for _ in 0..<4 {
            press(text, #selector(NSResponder.moveWordRight(_:)))
            seen.append(NotesRules.html(NotesRules.markdown(
                text.string as NSString, in: NSRange(location: 0, length: text.selectedRange().location))))
        }
        XCTAssertEqual(seen, [
            "<p>one</p>", "<p>one <strong>two</strong></p>", "<p>one <strong>two</strong> <code>three</code></p>",
            "<p>one <strong>two</strong> <code>three</code> four</p>",
        ])
        for _ in 0..<2 { press(text, #selector(NSResponder.moveWordLeft(_:))) }
        press(text, #selector(NSResponder.deleteWordBackward(_:)))
        XCTAssertEqual(text.string, "one `three` four")
        press(text, #selector(NSResponder.deleteToEndOfLine(_:)))
        XCTAssertEqual(text.string, "one ")
    }

    func testReturnAndBackspaceInAHeading() {
        let (_, text) = edited("")
        type(text, "# Top\nbody")
        XCTAssertEqual(text.string, "# Top\nbody")
        text.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertEqual(text.selectedRange().location, 2)
        press(text, #selector(NSResponder.deleteBackward(_:)))
        XCTAssertEqual(text.string, "Top\nbody")
    }

    func testTheSlashMenu() {
        let (window, text) = edited("a **b**\n")
        type(text, "/check")
        XCTAssertEqual(window.childWindows?.count, 1)
        press(text, #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(text.string, "a **b**\n- [ ] ")
        XCTAssertEqual(window.childWindows?.count ?? 0, 0)
        type(text, "milk")
        XCTAssertEqual(text.string, "a **b**\n- [ ] milk")
        type(text, " /head")
        press(text, #selector(NSResponder.moveDown(_:)))
        press(text, #selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(text.string, "a **b**\n## milk ")
        type(text, "/zzz ")
        XCTAssertTrue(text.string.hasSuffix("milk /zzz "), "nothing by that name: what was typed stays")
        XCTAssertEqual(window.childWindows?.count ?? 0, 0)
        type(text, "/")
        press(text, #selector(NSResponder.cancelOperation(_:)))
        XCTAssertTrue(window.firstResponder === text, "Escape shuts the menu, not the panel")
        XCTAssertEqual(window.childWindows?.count ?? 0, 0)
    }

    func testTheFormatBarStandsOverASelection() {
        let (window, text) = edited("a\nb\nc\none two three\n[site](https://a.example)")
        XCTAssertEqual(window.childWindows?.count ?? 0, 0, "none on a caret")
        text.setSelectedRange(NSRange(location: 10, length: 3))
        let bar = window.childWindows?.first as? NotesFormatBar
        XCTAssertNotNil(bar)
        XCTAssertEqual(bar?.on, [])
        let word = text.firstRect(forCharacterRange: NSRange(location: 10, length: 3), actualRange: nil)
        XCTAssertEqual(bar?.frame.minY, word.maxY + NotesFormatBar.gap, "over the line")
        text.setSelectedRange(NSRange(location: 0, length: 1))
        let top = text.firstRect(forCharacterRange: NSRange(location: 0, length: 1), actualRange: nil)
        XCTAssertEqual(bar?.frame.maxY, top.minY - NotesFormatBar.gap, "no room over the window's first line")
        text.setSelectedRange(NSRange(location: 10, length: 3))
        bar?.toggle(.bold)
        XCTAssertEqual(text.string, "a\nb\nc\none **two** three\n[site](https://a.example)")
        XCTAssertTrue(window.firstResponder === text)
        XCTAssertEqual(bar?.on, [.bold])
        XCTAssertEqual(window.childWindows?.count, 1)
        bar?.toggle(.bold)
        XCTAssertEqual(text.string, "a\nb\nc\none two three\n[site](https://a.example)")
        text.setSelectedRange(NSRange(location: 2, length: 0))
        XCTAssertEqual(window.childWindows?.count ?? 0, 0)
        text.setSelectedRange(NSRange(location: 10, length: 3))
        XCTAssertEqual(window.childWindows?.count, 1)
        _ = window.makeFirstResponder(nil)
        XCTAssertEqual(window.childWindows?.count ?? 0, 0, "gone with the caret")
    }

    func testTheFormatBarKeepsToThePage() {
        let size = NSSize(width: 150, height: 28)
        let first = NSRect(x: 40, y: 500, width: 30, height: 16)
        let last = NSRect(x: 10, y: 468, width: 50, height: 16)
        XCTAssertEqual(
            NotesFormatBar.origin(size: size, first: first, last: last, sides: 10...300, roof: 600),
            NSPoint(x: 40, y: 522))
        XCTAssertEqual(
            NotesFormatBar.origin(size: size, first: first, last: last, sides: 10...300, roof: 530),
            NSPoint(x: 40, y: 434), "no room above: under the last line")
        XCTAssertEqual(
            NotesFormatBar.origin(size: size, first: first, last: last, sides: 10...160, roof: 600).x, 10,
            "kept inside the field")
    }

    func testListsAreTyped() {
        let (_, text) = edited("")
        type(text, "[] milk\neggs\n\nafter")
        XCTAssertEqual(text.string, "- [ ] milk\n- [ ] eggs\nafter")
        press(text, #selector(NSResponder.insertNewline(_:)))
        type(text, "1. a\nb")
        press(text, #selector(NSResponder.insertTab(_:)))
        XCTAssertTrue(text.string.hasSuffix("after\n1. a\n\t2. b"))
        press(text, #selector(NSResponder.insertBacktab(_:)))
        XCTAssertTrue(text.string.hasSuffix("\n1. a\n2. b"))
    }

    func testTheCaretStaysOutOfAListLinesMarks() {
        let (_, text) = edited("a\n- [ ] b", at: 8)
        press(text, #selector(NSResponder.moveLeft(_:)))
        XCTAssertEqual(text.selectedRange().location, 1)
        press(text, #selector(NSResponder.moveRight(_:)))
        XCTAssertEqual(text.selectedRange().location, 8)
        press(text, #selector(NSResponder.moveToBeginningOfLine(_:)))
        XCTAssertEqual(text.selectedRange().location, 8)
        press(text, #selector(NSResponder.moveLeft(_:)))
        press(text, #selector(NSResponder.deleteForward(_:)))
        XCTAssertEqual(text.string, "ab")
    }

    func testBackspaceAndUndo() {
        let (_, text) = edited("- [ ] b", at: 6)
        press(text, #selector(NSResponder.deleteBackward(_:)))
        XCTAssertEqual(text.string, "b")
        text.undoManager?.undo()
        XCTAssertEqual(text.string, "- [ ] b")
        XCTAssertEqual(shown(text), "b")
        text.setSelectedRange(NSRange(location: 6, length: 1))
        text.notesBold(nil)
        XCTAssertEqual(text.string, "- [ ] **b**")
        text.notesBold(nil)
        XCTAssertEqual(text.string, "- [ ] b")
    }

    func testATickIsWritten() {
        let model = Model(notes: "a\n- [ ] b")
        let (_, _, text) = mount(model)
        let box = (0..<60).lazy.map { NSPoint(x: 8, y: CGFloat($0)) }.first { text.check(at: $0) != nil }
        XCTAssertEqual(box.flatMap(text.check(at:)), 2)
        text.notes?.tick(line: 2)
        XCTAssertEqual(model.writes.map(\.text), ["a\n- [x] b"])
    }

    func testCopyAndPaste() {
        let board = NSPasteboard(name: NSPasteboard.Name("app.monoplan.test.\(UUID())"))
        defer { board.releaseGlobally() }
        let (_, text) = edited("")
        text.write("- **a**\n- b", to: board)
        XCTAssertEqual(board.string(forType: .html), "<ul><li><strong>a</strong></li><li>b</li></ul>")
        text.paste(from: board)
        XCTAssertEqual(text.string, "- **a**\n- b")
        text.write("plain", to: board)
        XCTAssertNil(board.string(forType: .html))
        text.write("https://x.y", to: board)
        text.setSelectedRange(NSRange(location: 10, length: 1))
        text.paste(from: board)
        XCTAssertEqual(text.string, "- **a**\n- [b](https://x.y)")
    }

    func testNotesFromElsewhereUnderACaretInMarkdown() {
        let model = Model(notes: "- [ ] milk\n**b**")
        let (window, _, text) = mount(model)
        _ = window.makeFirstResponder(text)
        text.setSelectedRange(NSRange(location: 14, length: 0))
        model.notes = "# Shop\n- [x] milk\n**b**"
        pump()
        XCTAssertEqual(text.selectedRange().location, 21)
        XCTAssertEqual(shown(text), "Shop\nmilk\nb")
        // Half a mark, as two merged edits can leave.
        model.notes = "# Shop\n- [x] milk\n**b*"
        pump()
        XCTAssertEqual(shown(text), "Shop\nmilk\n*b")
    }

    func testAnInputMethodIsLeftAlone() {
        let (_, text) = edited("- a **b** ")
        text.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(text.hasMarkedText())
        XCTAssertEqual(text.string, "- a **b** か")
        text.insertText("**仮**", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(text.string, "- a **b** **仮**")
        XCTAssertEqual(shown(text), "a b 仮")
    }

    func testPlainTypingIsOneUndo() {
        let (_, text) = edited("**b**\n")
        type(text, "one two")
        text.undoManager?.undo()
        XCTAssertEqual(text.string, "**b**\n", "the view's own typing, not an edit a letter")
    }

    /// Only `\n` ends a line, though the text view wraps at others too.
    func testSeparatorsInALineLeaveItOne() {
        for separator in ["\r", "\u{2028}", "\u{2029}"] {
            let (_, text) = edited("- **a**\(separator)**b** c\nd", at: 0)
            XCTAssertEqual(shown(text), "a\(separator)b c\nd")
            let at = (text.string as NSString).range(of: "b").location
            let font = text.textStorage?.attribute(.font, at: at, effectiveRange: nil) as? NSFont
            XCTAssertTrue(font?.fontDescriptor.symbolicTraits.contains(.bold) == true)
        }
    }

    // MARK: Files

    private static let id = String(repeating: "0123456789abcdef", count: 2)
    private static let line = "[a.pdf](file:\(id))"

    private func file(_ id: String = id, _ name: String = "a.pdf") -> ItemFile {
        ItemFile(id: id, name: name, mime: "application/pdf", size: 1200, createdAt: 0, width: nil, height: nil)
    }

    private func rows(_ text: NotesTextView) -> [NotesRowLook] { text.fileRows(in: text.bounds).map(\.look) }

    func testAFileIsARow() {
        let model = Model(notes: "ab\n\(Self.line)\ncd")
        model.own = [file()]
        let (window, _, text) = mount(model)
        XCTAssertEqual(shown(text), "ab\n\ncd")
        let row = text.fileRows(in: text.bounds)[0]
        XCTAssertEqual(row.look.name, "a.pdf")
        XCTAssertTrue(row.look.opens)
        XCTAssertEqual(row.row.height, NotesRowLook.rowHeight)
        XCTAssertGreaterThan(row.row.minY, 10)
        XCTAssertLessThanOrEqual(row.row.maxY, text.frame.height - 15)
        XCTAssertLessThan(text.frame.height, 2 * NotesRowLook.rowHeight, "its width does not wrap it")
        XCTAssertEqual(model.finds, [])

        // It is a card selected whole: the arrows step onto it and off
        // it in one, the caret kept after it, and Delete takes it out.
        _ = window.makeFirstResponder(text)
        let start = 3, end = 3 + Self.line.utf16.count
        text.setSelectedRange(NSRange(location: 2, length: 0))
        var at: [Int] = []
        for _ in 0..<2 { text.moveRight(nil); at.append(text.selectedRange().location) }
        for _ in 0..<2 { text.moveLeft(nil); at.append(text.selectedRange().location) }
        XCTAssertEqual(at, [end, end + 1, end, 2])
        text.setSelectedRange(NSRange(location: start, length: 0))
        XCTAssertEqual(text.selectedRange().location, end, "put before it, the caret goes after")
        text.moveWordRight(nil)
        XCTAssertEqual(text.selectedRange().location, end + 1)
        text.setSelectedRange(NSRange(location: end, length: 0))
        text.moveWordLeftAndModifySelection(nil)
        XCTAssertEqual(text.selectedRange(), NSRange(location: start, length: end - start))
        text.setSelectedRange(NSRange(location: start + 4, length: 3))
        XCTAssertEqual(text.selectedRange(), NSRange(location: start, length: end - start), "selected whole")
        text.setSelectedRange(NSRange(location: end, length: 0))
        press(text, #selector(NSResponder.deleteWordBackward(_:)))
        XCTAssertEqual(text.string, "ab\n\ncd")
        text.undoManager?.undo()
        XCTAssertEqual(text.string, model.notes)
        XCTAssertEqual(rows(text).count, 1)
        // Typed on the card, it goes under it; Delete from before does
        // what Backspace does from after.
        text.setSelectedRange(NSRange(location: end, length: 0))
        text.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(text.string, "ab\n\(Self.line)\nx\ncd")
        text.undoManager?.undo()
        text.setSelectedRange(NSRange(location: end, length: 0))
        press(text, #selector(NSResponder.deleteForward(_:)))
        XCTAssertEqual(text.string, "ab\n\ncd")
    }

    private func click(_ text: NotesTextView, at point: NSPoint) {
        let event = NSEvent.mouseEvent(
            with: .leftMouseDown, location: text.convert(point, to: nil), modifierFlags: [], timestamp: 0,
            windowNumber: text.window!.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        text.mouseDown(with: event)
    }

    func testAClickSelectsAFileAndItsMenuSavesIt() {
        let model = Model(notes: "ab\n\(Self.line)\ncd")
        model.own = [file()]
        let (_, _, text) = mount(model)
        let row = text.fileRows(in: text.bounds)[0]
        let end = 3 + Self.line.utf16.count
        // Anywhere on the card but its "…": selected, not saved.
        click(text, at: NSPoint(x: row.row.minX + 20, y: row.row.midY))
        XCTAssertEqual(text.selectedRange(), NSRange(location: end, length: 0))
        XCTAssertTrue(text.window?.firstResponder === text)
        XCTAssertEqual(model.opened, [])
        // The "…" is at the card's end, and its menu is the right
        // click's.
        let menuRect = row.look.menuRect(in: row.row)
        XCTAssertTrue(row.look.cardRect(in: row.row).contains(menuRect))
        let found = text.file(at: NSPoint(x: menuRect.midX, y: menuRect.midY))
        XCTAssertEqual(found?.id, Self.id)
        XCTAssertEqual(found?.menu, menuRect)
        XCTAssertNil(text.file(at: NSPoint(x: row.row.midX, y: 4)), "a line of text is no file")
        let menu = text.fileMenu(Self.id, line: row.line!)
        XCTAssertEqual(menu.items.map(\.title), ["Download", "Delete"])
        menu.performActionForItem(at: 0)
        XCTAssertEqual(model.opened, [Self.id])
        XCTAssertEqual(model.removed, [], "a delete asks first")
    }

    func testAFileThatEndsTheNotesIsSelectedFromBeforeIt() {
        let model = Model(notes: "ab\n\(Self.line)")
        model.own = [file()]
        let (_, _, text) = mount(model)
        let row = text.fileRows(in: text.bounds)[0]
        click(text, at: NSPoint(x: row.row.minX + 20, y: row.row.midY))
        XCTAssertEqual(text.selectedRange(), NSRange(location: 3, length: 0))
    }

    // MARK: Pictures

    private func png(_ width: Int, _ height: Int) -> Data {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        return rep.representation(using: .png, properties: [:])!
    }

    private func picture(_ id: String, width: UInt32?, height: UInt32?) -> ItemFile {
        ItemFile(id: id, name: "shot.png", mime: "image/png", size: 1200, createdAt: 0, width: width, height: height)
    }

    func testAPictureIsDrawnAtItsOwnSizeInItsLine() {
        let small = String(repeating: "1", count: 32), wide = String(repeating: "2", count: 32)
        let model = Model(notes: "ab\n![shot.png](file:\(small))\n![shot.png](file:\(wide))\ncd")
        model.own = [picture(small, width: 100, height: 40), picture(wide, width: 800, height: 200)]
        model.pictures = [small: png(100, 40), wide: png(800, 200)]
        let (window, hosting, text) = mount(model)
        // On their way, their room is held by the sizes their entries have.
        let width = text.textContainer!.size.width
        var rows = text.fileRows(in: text.bounds)
        XCTAssertEqual(rows.map { $0.picture != nil }, [true, true])
        XCTAssertEqual(rows.map(\.row.height), [44, 200 * width / 800 + 4].map { ceil($0) })
        pump(0.5)
        hosting.layoutSubtreeIfNeeded()
        rows = text.fileRows(in: text.bounds)
        XCTAssertEqual(rows.map { $0.picture?.image?.width }, [100, 800])
        // Never larger than it is, nor wider than the text.
        XCTAssertEqual(rows.map(\.row.height), [44, 200 * width / 800 + 4].map { ceil($0) })
        XCTAssertEqual(NotesImages.rect(rows[0].picture!, in: rows[0].row).size, CGSize(width: 100, height: 40))
        XCTAssertEqual(NotesImages.rect(rows[1].picture!, in: rows[1].row).width, width)
        XCTAssertGreaterThanOrEqual(text.frame.height, rows[1].row.maxY)
        XCTAssertEqual(model.fetched.sorted(), [small, wide], "fetched once each")

        // A click selects it whole, the caret after it; it is not saved.
        _ = window.makeFirstResponder(text)
        let end = 3 + "![shot.png](file:\(small))".utf16.count
        text.setSelectedRange(NSRange(location: 3, length: 0))
        XCTAssertEqual(text.selectedRange().location, end)
        XCTAssertEqual(model.opened, [])
    }

    func testAPictureWithNoSizeIsACardUntilItIsHere() {
        let id = String(repeating: "3", count: 32)
        let model = Model(notes: "![shot.png](file:\(id))")
        model.own = [picture(id, width: nil, height: nil)]
        model.pictures = [id: png(60, 30)]
        let (_, hosting, text) = mount(model)
        var row = text.fileRows(in: text.bounds)[0]
        if row.picture == nil { XCTAssertEqual(row.row.height, NotesRowLook.rowHeight) }
        pump(0.5)
        hosting.layoutSubtreeIfNeeded()
        row = text.fileRows(in: text.bounds)[0]
        XCTAssertEqual(row.picture?.image?.height, 30)
        XCTAssertEqual(row.row.height, 34)
    }

    func testBytesThatAreNoPictureAreACard() {
        let svg = String(repeating: "4", count: 32), written = String(repeating: "5", count: 32)
        // One whose bytes are not a picture's, and a picture whose line
        // is written as a file's.
        let model = Model(notes: "![shot.png](file:\(svg))\n[shot.png](file:\(written))")
        model.own = [picture(svg, width: 100, height: 40), picture(written, width: 100, height: 40)]
        model.pictures = [svg: Data("<svg xmlns='http://www.w3.org/2000/svg'/>".utf8), written: png(100, 40)]
        let (_, hosting, text) = mount(model)
        pump(0.5)
        hosting.layoutSubtreeIfNeeded()
        let rows = text.fileRows(in: text.bounds)
        XCTAssertEqual(rows.map { $0.picture == nil }, [true, true])
        XCTAssertEqual(rows.map(\.row.height), [NotesRowLook.rowHeight, NotesRowLook.rowHeight])
        XCTAssertEqual(rows.map(\.look.opens), [true, true])
        XCTAssertEqual(model.fetched, [svg], "a file's line is never fetched to be drawn")
    }

    func testAPictureOverTheEdgeGoesUpSmaller() throws {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 3000, pixelsHigh: 1500, bitsPerSample: 8, samplesPerPixel: 3,
            hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let url = try AttachmentFiles.tempURL(name: "big.png")
        defer { AttachmentFiles.discard(url) }
        try rep.representation(using: .png, properties: [:])!.write(to: url)
        // "File" keeps the original, and still knows its size.
        let kept = NotesImages.prepare(url, shrink: false)
        XCTAssertEqual(kept.url, url)
        XCTAssertEqual(kept.size, NotesImageSize(width: 3000, height: 1500))
        // Pasted or dropped, it is shrunk; with nothing to see through, a JPEG.
        let sent = NotesImages.prepare(url, shrink: true)
        defer { AttachmentFiles.discard(sent.url) }
        XCTAssertTrue(sent.made)
        XCTAssertEqual(sent.url.lastPathComponent, "big.jpg")
        XCTAssertEqual(sent.size, NotesImageSize(width: 2048, height: 1024))
        XCTAssertEqual(imageMime(bytes: try Data(contentsOf: sent.url).prefix(32)), "image/jpeg")
        // What is no picture goes up as it is, with no size.
        let text = try AttachmentFiles.tempURL(name: "a.txt")
        defer { AttachmentFiles.discard(text) }
        try Data("words".utf8).write(to: text)
        let plain = NotesImages.prepare(text, shrink: true)
        XCTAssertEqual(plain.url, text)
        XCTAssertNil(plain.size)
    }

    func testAfterTheFileThatEndsTheNotes() {
        let model = Model(notes: "ab\n\(Self.line)")
        model.own = [file()]
        let (window, _, text) = mount(model)
        _ = window.makeFirstResponder(text)
        let start = 3, end = 3 + Self.line.utf16.count
        // Before it is the card, after it a place of its own, with the
        // room of a line under the card for its caret.
        text.setSelectedRange(NSRange(location: start, length: 0))
        XCTAssertEqual(text.selectedRange().location, start)
        XCTAssertEqual(text.endCaretRoom, 0)
        text.moveRight(nil)
        XCTAssertEqual(text.selectedRange().location, end)
        XCTAssertGreaterThan(text.endCaretRoom, 0)
        // Backspace goes back onto the card and takes nothing out.
        press(text, #selector(NSResponder.deleteBackward(_:)))
        XCTAssertEqual(text.string, model.notes)
        XCTAssertEqual(text.selectedRange().location, start)
        // Typed with the card selected, it goes under it all the same.
        text.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(text.string, "ab\n\(Self.line)\nx")
        XCTAssertEqual(text.endCaretRoom, 0)
    }

    func testAFileOfAnotherItemOrOfNone() {
        let gone = String(repeating: "f", count: 32)
        let model = Model(notes: "\(Self.line)\n![b.png](file:\(gone))")
        model.others = [Self.id: file(Self.id, "renamed.pdf")]
        let (_, _, text) = mount(model)
        _ = rows(text)
        pump()
        XCTAssertEqual(rows(text).map(\.name), ["renamed.pdf", "b.png"])
        XCTAssertEqual(rows(text).map(\.opens), [true, false])
        XCTAssertEqual(model.finds.count, 2, "asked for once")
    }

    func testAnUploadLandsUnderItsLine() {
        let model = Model(notes: "ab\ncd")
        let (window, hosting, text) = mount(model)
        _ = window.makeFirstResponder(text)
        text.setSelectedRange(NSRange(location: 1, length: 0))
        let before = text.frame.height
        text.notes?.addFiles([URL(fileURLWithPath: "/a.pdf"), URL(fileURLWithPath: "/b.pdf")], shrink: false, at: nil)
        pump()
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(text.frame.height, before + 2 * NotesRowLook.rowHeight, accuracy: 1)
        XCTAssertEqual(text.string, "ab\ncd", "no part of the text yet")
        let tops = text.fileRows(in: text.bounds).map(\.row.minY)
        XCTAssertEqual(tops.count, 2)
        XCTAssertGreaterThan(tops[0], 10)
        XCTAssertLessThan(tops[0], 25)

        // Typing goes on; the line is not split.
        XCTAssertEqual(model.attaches.count, 1, "one after the other")
        type(text, "x")
        model.attaches[0].done(.success(NotesFileRef(id: Self.id, name: "a.pdf", image: false)))
        XCTAssertEqual(text.string, "axb\n\(Self.line)\ncd")
        XCTAssertEqual(text.selectedRange().location, 2)
        XCTAssertEqual(model.writes.last?.text, text.string, "written at once")
        // The next one goes under it, or says why not.
        pump()
        XCTAssertEqual(model.attaches.count, 2)
        model.attaches[1].done(.failure(EngineError.Failed(message: "too big")))
        pump()
        let failed = text.fileRows(in: text.bounds).filter { $0.upload != nil }
        XCTAssertEqual(failed.count, 1)
        XCTAssertTrue(failed[0].look.failed && failed[0].look.dismisses)
        text.notes?.dismissUpload(failed[0].upload!)
        XCTAssertEqual(rows(text).count, 1)
    }

    func testFilesFollowTheCaretInOrder() {
        let model = Model(notes: "")
        let (window, hosting, text) = mount(model)
        _ = window.makeFirstResponder(text)
        text.notes?.addFiles([URL(fileURLWithPath: "/a.pdf"), URL(fileURLWithPath: "/b.png")], shrink: false, at: nil)
        pump()
        hosting.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(text.frame.height, 2 * NotesRowLook.rowHeight, "room under the last line")
        let other = String(repeating: "f", count: 32)
        model.attaches[0].done(.success(NotesFileRef(id: Self.id, name: "a.pdf", image: false)))
        pump()
        model.attaches[1].done(.success(NotesFileRef(id: other, name: "b.png", image: true)))
        XCTAssertEqual(text.string, "\(Self.line)\n![b.png](file:\(other))")
        XCTAssertEqual(text.selectedRange().location, text.string.utf16.count)
        type(text, "x")
        XCTAssertTrue(text.string.hasSuffix(")\nx"))
    }

    func testAnUploadOutlivesTheField() {
        let model = Model(notes: "ab")
        let (window, _, text) = mount(model)
        text.notes?.addFiles([URL(fileURLWithPath: "/a.pdf"), URL(fileURLWithPath: "/b.pdf")], shrink: false, at: nil)
        model.isOpen = false
        pump()
        XCTAssertNil(find(window.contentView!))
        model.attaches[0].done(.success(NotesFileRef(id: Self.id, name: "a.pdf", image: false)))
        pump()
        XCTAssertEqual(model.attaches.count, 2, "the rest still go up")
        XCTAssertEqual(model.writes, [])
    }

    func testFilesArePasted() {
        let model = Model(notes: "")
        let (window, _, text) = mount(model)
        _ = window.makeFirstResponder(text)
        let board = NSPasteboard(name: NSPasteboard.Name("monoplan-notes-files-test"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.writeObjects([URL(fileURLWithPath: "/tmp/a.pdf") as NSURL])
        text.paste(from: board)
        pump()
        XCTAssertEqual(model.attaches.map(\.url.lastPathComponent), ["a.pdf"])

        let picture = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        // A document app's text, with its picture.
        board.clearContents()
        board.setData(picture.tiffRepresentation!, forType: .tiff)
        board.setString("words", forType: .string)
        text.paste(from: board)
        pump()
        XCTAssertEqual(text.string, "words")
        XCTAssertEqual(model.attaches.count, 1)

        // A screenshot goes up after the one still on its way.
        board.clearContents()
        board.setData(picture.tiffRepresentation!, forType: .tiff)
        text.paste(from: board)
        pump()
        XCTAssertEqual(model.attaches.last?.url.lastPathComponent, "image.png")
        XCTAssertTrue(FileManager.default.fileExists(atPath: model.attaches.last!.url.path))
        model.attaches.last?.done(.failure(EngineError.Stopped))
        XCTAssertFalse(FileManager.default.fileExists(atPath: model.attaches.last!.url.path))
    }

    func testABinnedItemsNotesAreOnlyShown() {
        let model = Model(notes: "**b**\n\(Self.line)")
        model.own = [file()]
        model.locked = true
        let (window, _, text) = mount(model)
        _ = window.makeFirstResponder(text)
        XCTAssertEqual(shown(text), "b\n")
        press(text, #selector(NSResponder.deleteBackward(_:)))
        text.insertText("x", replacementRange: text.selectedRange())
        XCTAssertEqual(text.string, model.notes)
        text.notes?.openFile(Self.id)
        XCTAssertEqual(model.opened, [Self.id])
        // Its files are saved, not deleted.
        let row = text.fileRows(in: text.bounds)[0]
        XCTAssertEqual(text.fileMenu(Self.id, line: row.line!).items.map(\.title), ["Download"])
    }

    func testLongNotesKeepUpWithTyping() {
        let (_, text) = edited(String(repeating: "- [ ] some **bold** text and a [link](https://x.y)\n", count: 2000))
        let start = Date()
        type(text, "twenty characters ok")
        let each = Date().timeIntervalSince(start) / 20
        print("NOTES per keystroke: \(each * 1000) ms")
        XCTAssertLessThan(each, 0.05)
    }

    /// Set MONOPLAN_NOTES_PNG to a path to have a look.
    func testPicture() throws {
        guard let path = ProcessInfo.processInfo.environment["MONOPLAN_NOTES_PNG"] else { throw XCTSkip("no path") }
        let notes = "# Trip to **Kyoto**\nBook the *early* train, ~~not the bus~~, see [timetable](https://x.y).\n## Pack\n"
            + "- [x] passport\n- [ ] a long one that has to wrap on to a second row here\n\t- [ ] nested\n- bullet with `code`\n"
            + "1. first\n2. ==second==\n\(Self.line)\n![a long name that has to be cut.png](file:\(String(repeating: "f", count: 32)))\n"
            + "![shot.png](file:\(String(repeating: "7", count: 32)))\n"
            + "And **this bold** bit\n- [ ] "
        let model = Model(notes: notes)
        let shot = String(repeating: "7", count: 32)
        model.own = [file(), picture(shot, width: 320, height: 180)]
        let drawn = NSImage(size: NSSize(width: 320, height: 180), flipped: false) { rect in
            NSGradient(starting: .systemTeal, ending: .systemIndigo)?.draw(in: rect, angle: 30)
            return true
        }
        model.pictures = [shot: NSBitmapImageRep(data: drawn.tiffRepresentation!)!.representation(using: .png, properties: [:])!]
        let (window, _, text) = mount(model)
        window.appearance = NSAppearance(named: .aqua)
        window.setContentSize(NSSize(width: 200, height: 600))
        _ = window.makeFirstResponder(text)
        text.setSelectedRange((notes as NSString).range(of: "this bold"))
        text.setSelectedRange(NSRange(location: text.selectedRange().location, length: 0))
        text.notes?.addFiles([URL(fileURLWithPath: "/one.zip"), URL(fileURLWithPath: "/two.zip")], shrink: false, at: nil)
        pump()
        model.attaches[0].done(.failure(EngineError.Failed(message: "Too big")))
        text.notes?.addFiles([URL(fileURLWithPath: "/end.mov")], shrink: false, at: notes.utf16.count)
        pump(0.5)
        let rep = text.bitmapImageRepForCachingDisplay(in: text.bounds)!
        text.cacheDisplay(in: text.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
    }
}
