import AppKit
import MonoplanCore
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
            toggle: { _, _ in }, move: { _, _, _ in }, add: { _, state in added.append(state) },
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
}
