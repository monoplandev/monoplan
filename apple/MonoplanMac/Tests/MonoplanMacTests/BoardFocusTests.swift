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
            toggle: { _, _ in }, move: { _, _, _ in },
            open: lanes.flatMap { $0.rows.map(\.id) },
            capture: { state in
                DraftCapture(
                    began: { _ in }, typed: { _ in },
                    submitted: { _, before, _ in
                        added.append(state)
                        XCTAssertEqual(before, "backlog-0", "an empty lane's top: the list's")
                    },
                    ended: { _, _ in })
            },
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
        // Return carries on: the keyboard stays in the lane's draft.
        XCTAssertEqual(BoardView.lane(of: window.firstResponder), .inProgress)
        XCTAssertTrue(window.firstResponder is NSTextView)
    }

    /// N with a card selected: the draft card opens below it, its items
    /// placed above the list's next open item; Return carries on, the
    /// card made taking the waiting title's place; Escape ends.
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
        // A card of another lane between todo-1 and todo-2 in the list.
        let open = ["todo-0", "todo-1", "backlog-x", "todo-2"]
        var sent: [(String?, DraftEnd)] = []
        var began: [String?] = []
        var typed: [String] = []
        var counted: [[ItemListRow]] = []
        let capture = { (_: ItemState) in
            DraftCapture(
                began: { began.append($0) }, typed: { typed.append($0) },
                submitted: { _, before, end in sent.append((before, end)) },
                ended: { _, _ in })
        }
        func board(_ lanes: [BoardLane], selected: String?) -> BoardView {
            BoardView(
                surface: Surface(list: "test"), lanes: lanes, hidden: [], selected: selected,
                current: { lanes }, select: { _ in }, selectedCount: { counted.append($0) },
                toggle: { _, _ in }, move: { _, _, _ in }, open: open, capture: capture,
                hide: { _ in }, menu: { _ in [] })
        }
        let first = board(lanes, selected: "todo-1")
        let strip = BoardStrip()
        let coordinator = first.makeCoordinator()
        defer { withExtendedLifetime(coordinator) {} }
        coordinator.build(strip)
        window.contentView = strip
        coordinator.apply(first)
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
        XCTAssertEqual(began, ["backlog-x"])
        XCTAssertEqual(counted.last?.map(\.id), [])

        // The draft sits in the lane's list, between the selected card
        // and the one after it.
        var view: NSView? = editor
        while let at = view, !(at is DndListView) { view = at.superview }
        let list = try XCTUnwrap(view as? DndListView)
        func frames() -> [String: CGRect] {
            list.layoutSubtreeIfNeeded()
            return Dictionary(uniqueKeysWithValues: list.debugFrame.rows.map { ($0.key, $0.frame) })
        }
        var trailer = try XCTUnwrap(list.debugFrame.trailer)
        XCTAssertEqual(trailer.minY, try XCTUnwrap(frames()["todo-1"]).maxY, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(frames()["todo-2"]).minY, trailer.maxY, accuracy: 0.5)

        editor.insertText("Test", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(typed.last, "Test")
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(sent.map(\.0), ["backlog-x"])
        XCTAssertEqual(sent.map(\.1), [.returned])
        // A fresh draft at once, under the title waiting to land.
        let again = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertEqual(again.string, "")
        trailer = try XCTUnwrap(list.debugFrame.trailer)
        let under = try XCTUnwrap(frames()["todo-2"])

        // Its card lands where the title waited: nothing under it moves.
        var landed = lanes
        landed[0].rows.insert(ItemListRow(id: "made", workspace: nil, text: "Test", state: .todo), at: 2)
        coordinator.apply(board(landed, selected: nil))
        let now = frames()
        XCTAssertEqual(try XCTUnwrap(now["made"]).minY, trailer.minY, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(now["todo-2"]).minY, under.minY, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(list.debugFrame.trailer).minY, try XCTUnwrap(now["made"]).maxY, accuracy: 0.5)

        // Escape with a title: sent, and the draft ends.
        again.insertText("Last", replacementRange: NSRange(location: NSNotFound, length: 0))
        again.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(sent.map(\.1), [.returned, .escaped])
        XCTAssertFalse(window.firstResponder is NSTextView)
    }
}
