import AppKit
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
}
