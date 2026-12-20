import AppKit
import MonoplanCore
import MonoplanDnd
import XCTest
@testable import MonoplanMac

/// N in a list: the new-item row opens below the selected row, the
/// selection given up for it, and goes back to the end once left.
@MainActor
final class ListAddRowTests: XCTestCase {
    func testNewItemRowBelowTheSelectedRow() throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let rows = (0..<4).map { ItemListRow(id: "r\($0)", workspace: nil, text: "Row", state: .backlog) }
        var began: [String?] = []
        var submitted: [(String, Bool, Bool)] = []
        var counted: [[String]] = []
        let item = ItemList(
            surface: Surface(list: "test"), rows: rows, selected: "r1", reorder: true,
            select: { _ in }, selectedCount: { counted.append($0.map(\.id)) },
            toggle: { _, _ in }, move: { _, _ in }, menu: { _ in [] },
            capture: ItemListCapture(
                began: { began.append($0) }, typed: { _ in },
                submitted: { text, chained, _, escaped in submitted.append((text, chained, escaped)) },
                ended: { _, _ in }, settled: 0))
        let coordinator = item.makeCoordinator()
        defer { withExtendedLifetime(coordinator) {} }
        let list = DndListView()
        list.model.config.itemHeight = 32
        list.dataSource = coordinator
        list.delegate = coordinator
        list.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        window.contentView = list
        coordinator.apply(item, to: list)
        list.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(list.selectedKeys, ["r1"])
        XCTAssertEqual(counted.last, ["r1"])

        XCTAssertTrue(coordinator.openAddRow(list))
        list.layoutSubtreeIfNeeded()
        XCTAssertEqual(began, ["r2"])
        XCTAssertEqual(list.selectedKeys, [])
        XCTAssertEqual(counted.last, [])
        let frame = list.debugFrame
        let trailer = try XCTUnwrap(frame.trailer)
        let tops: [String: CGRect] = Dictionary(uniqueKeysWithValues: frame.rows.map { ($0.key, $0.frame) })
        let r1 = try XCTUnwrap(tops["r1"])
        let r2 = try XCTUnwrap(tops["r2"])
        XCTAssertEqual(trailer.minY, r1.maxY, accuracy: 0.5)
        XCTAssertEqual(r2.minY, trailer.maxY, accuracy: 0.5)

        // Return sends and keeps the row in its place.
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("New", replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(submitted.map(\.0), ["New"])
        XCTAssertEqual(submitted.map(\.1), [true])
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(list.debugFrame.trailer?.minY ?? 0, trailer.minY, accuracy: 0.5)

        // Left: back at the end.
        window.makeFirstResponder(list)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        list.layoutSubtreeIfNeeded()
        let end = try XCTUnwrap(list.debugFrame.trailer)
        let after: [String: CGRect] = Dictionary(uniqueKeysWithValues: list.debugFrame.rows.map { ($0.key, $0.frame) })
        let last = try XCTUnwrap(after["r3"])
        XCTAssertEqual(end.minY, last.maxY, accuracy: 0.5)

        // Escape with a title keeps it: the item is made. Nothing is
        // selected now, so the row opens at the top.
        XCTAssertTrue(coordinator.openAddRow(list))
        let again = try XCTUnwrap(window.firstResponder as? NSTextView)
        again.insertText("Kept", replacementRange: NSRange(location: NSNotFound, length: 0))
        again.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(submitted.last?.0, "Kept")
        XCTAssertEqual(submitted.last?.1, false)
        XCTAssertEqual(submitted.last?.2, true, "by Escape: the panel follows the item")

        // The row holds its place until the item's row lands there:
        // the row under it never moves.
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        list.layoutSubtreeIfNeeded()
        func frames() -> [String: CGRect] {
            Dictionary(uniqueKeysWithValues: list.debugFrame.rows.map { ($0.key, $0.frame) })
        }
        let held = try XCTUnwrap(list.debugFrame.trailer)
        let underBefore = try XCTUnwrap(frames()["r0"])
        XCTAssertEqual(held.minY, 0, accuracy: 0.5)
        var landed = rows
        landed.insert(ItemListRow(id: "new", workspace: nil, text: "Kept", state: .backlog), at: 0)
        let next = ItemList(
            surface: Surface(list: "test"), rows: landed, selected: nil, reorder: true,
            select: { _ in }, toggle: { _, _ in }, move: { _, _ in }, menu: { _ in [] },
            capture: ItemListCapture(
                began: { _ in }, typed: { _ in }, submitted: { _, _, _, _ in }, ended: { _, _ in }, settled: 1))
        coordinator.apply(next, to: list)
        list.layoutSubtreeIfNeeded()
        let now = frames()
        XCTAssertEqual(try XCTUnwrap(now["new"]).minY, held.minY, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(now["r0"]).minY, underBefore.minY, accuracy: 0.5)
        XCTAssertEqual(list.debugFrame.trailer?.minY ?? 0, try XCTUnwrap(now["r3"]).maxY, accuracy: 0.5)
    }
}
