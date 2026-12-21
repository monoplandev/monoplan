import AppKit
import MonoplanCore
import MonoplanMacKit
import SwiftUI
import XCTest
@testable import MonoplanMac

/// The item panel's notes field in a window that is never shown: it
/// stands at the height of its text, writes what was typed after a
/// pause, and takes notes changed elsewhere only over nothing unsent.
final class NotesFieldTests: XCTestCase {
    private final class Model: ObservableObject {
        @Published var notes: String
        var writes: [NotesWrite] = []
        /// What a write answers with: the notes as it left them.
        var answer: (NotesWrite) -> String? = { $0.text }
        init(notes: String) { self.notes = notes }
    }

    private struct Host: View {
        @ObservedObject var model: Model
        var body: some View {
            NotesField(notes: model.notes) { write, _, done in
                model.writes.append(write)
                done(model.answer(write))
            }
            .frame(width: 200)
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
        let line = text.frame.height
        XCTAssertGreaterThan(line, 10)
        XCTAssertLessThan(line, 30)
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
            + "1. first\n2. ==second==\n\nAnd **this bold** bit\n- [ ] "
        let (window, _, text) = mount(Model(notes: notes))
        window.appearance = NSAppearance(named: .aqua)
        window.setContentSize(NSSize(width: 200, height: 460))
        _ = window.makeFirstResponder(text)
        text.setSelectedRange((notes as NSString).range(of: "this bold"))
        text.setSelectedRange(NSRange(location: text.selectedRange().location, length: 0))
        pump()
        let rep = text.bitmapImageRepForCachingDisplay(in: text.bounds)!
        text.cacheDisplay(in: text.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
    }
}
