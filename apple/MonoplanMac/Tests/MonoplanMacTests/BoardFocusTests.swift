import AppKit
import MonoplanCore
import MonoplanDnd
import XCTest
@testable import MonoplanMac

@MainActor
final class BoardFocusTests: XCTestCase {
    func testArrowsAcrossEmptyLanesAndCapture() throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 600), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let lanes = [ItemState.backlog, .review].map { state in
            BoardLane(state: state, rows: (0..<3).map {
                ItemListRow(id: "\(state)-\($0)", workspace: nil, text: "Card", state: state)
            })
        }
        var added: [ItemState] = []
        var selected: String?
        let board = BoardView(
            surface: Surface(list: "test"), lanes: lanes, hidden: [], selected: lanes[0].rows[1].id,
            current: { lanes }, select: { selected = $0?.id }, selectedCount: { _ in },
            toggle: { _, _ in }, move: { _, _, _ in }, capture: BoardCapture(
                began: { _, _ in }, typed: { _ in },
                submitted: { _, state, after, _, _ in
                    added.append(state)
                    XCTAssertNil(after, "an empty lane: its top")
                },
                ended: { _ in }),
            hide: { _ in }, menu: { _ in [] })
        let strip = BoardStrip()
        let coordinator = board.makeCoordinator()
        defer { withExtendedLifetime(coordinator) {} }
        coordinator.build(strip)
        window.contentView = strip
        coordinator.apply(board)
        strip.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(BoardView.lane(of: window.firstResponder), .backlog)

        func press(_ text: String, _ code: UInt16) {
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: text,
                charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
            window.firstResponder?.keyDown(with: event)
        }
        press("\u{f703}", 124)
        XCTAssertEqual(BoardView.lane(of: window.firstResponder), .todo)
        XCTAssertNil(selected)
        press("\u{f703}", 124)
        XCTAssertEqual(BoardView.lane(of: window.firstResponder), .inProgress)
        press("\u{f703}", 124)
        XCTAssertEqual(selected, lanes[1].rows[1].id)
        press("\u{f702}", 123)
        XCTAssertNil(selected)
        press("n", 45)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("Test", replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(added, [.inProgress])
        XCTAssertEqual(BoardView.lane(of: window.firstResponder), .inProgress)
    }

    /// N with a card selected: the draft card opens below it, and its
    /// item is asked for straight after that card.
    func testNewCardBelowTheSelectedCard() throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 600), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let lanes = [BoardLane(state: .todo, rows: (0..<3).map {
            ItemListRow(id: "todo-\($0)", workspace: nil, text: "Card", state: .todo)
        })]
        var added: [(ItemState, String?)] = []
        var began: [String?] = []
        var typed: [String] = []
        var counted: [[ItemListRow]] = []
        let board = BoardView(
            surface: Surface(list: "test"), lanes: lanes, hidden: [], selected: "todo-1",
            current: { lanes }, select: { _ in }, selectedCount: { counted.append($0) },
            toggle: { _, _ in }, move: { _, _, _ in },
            capture: BoardCapture(
                began: { _, after in began.append(after) }, typed: { typed.append($0) },
                submitted: { _, state, after, _, _ in added.append((state, after)) },
                ended: { _ in }),
            hide: { _ in }, menu: { _ in [] })
        let strip = BoardStrip()
        let coordinator = board.makeCoordinator()
        defer { withExtendedLifetime(coordinator) {} }
        coordinator.build(strip)
        window.contentView = strip
        coordinator.apply(board)
        strip.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(BoardView.lane(of: window.firstResponder), .todo)

        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "n",
            charactersIgnoringModifiers: "n", isARepeat: false, keyCode: 45)!
        window.firstResponder?.keyDown(with: event)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        // The panel hears of the draft, and no card stays selected.
        XCTAssertEqual(began, ["todo-1"])
        XCTAssertEqual(counted.last?.map(\.id), [])

        // The draft sits in the lane's list, between the selected card
        // and the one after it.
        var view: NSView? = editor
        while let at = view, !(at is DndListView) { view = at.superview }
        let list = try XCTUnwrap(view as? DndListView)
        list.layoutSubtreeIfNeeded()
        let frame = list.debugFrame
        let trailer = try XCTUnwrap(frame.trailer)
        let rows = Dictionary(uniqueKeysWithValues: frame.rows.map { ($0.key, $0.frame) })
        let above = try XCTUnwrap(rows["todo-1"])
        let below = try XCTUnwrap(rows["todo-2"])
        XCTAssertEqual(trailer.minY, above.maxY, accuracy: 0.5)
        XCTAssertEqual(below.minY, trailer.maxY, accuracy: 0.5)

        editor.insertText("Test", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(typed.last, "Test")
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(added.map(\.0), [.todo])
        XCTAssertEqual(added.map(\.1), ["todo-1"])
    }
}
