import AppKit
import MonoplanCore
import MonoplanDnd
import XCTest
@testable import MonoplanMac

/// A list's draft (`DraftSlot`): N opens it below the selected row,
/// the selection given up for it; Return sends and carries on, each
/// title waiting in the slot until its row lands in its place; Escape
/// sends and ends; nothing under the draft moves when a row lands.
@MainActor
final class ListAddRowTests: XCTestCase {
    private struct Sent: Equatable {
        let text: String
        let before: String?
        let end: DraftEnd
    }

    func testDraftBelowTheSelectedRow() throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var rows = (0..<4).map { ItemListRow(id: "r\($0)", workspace: nil, text: "Row", state: .backlog) }
        var began: [String?] = []
        var sent: [Sent] = []
        var ended: [Bool] = []
        var counted: [[String]] = []
        let draft = DraftCapture(
            began: { began.append($0) }, typed: { _ in },
            submitted: { sent.append(Sent(text: $0, before: $1, end: $2)) },
            ended: { cancelled, _ in ended.append(cancelled) })
        func list(_ rows: [ItemListRow], selected: String?) -> ItemList {
            ItemList(
                surface: Surface(list: "test"), rows: rows, selected: selected, reorder: true,
                select: { _ in }, selectedCount: { counted.append($0.map(\.id)) },
                toggle: { _, _ in }, move: { _, _ in }, menu: { _ in [] }, draft: draft)
        }
        let item = list(rows, selected: "r1")
        let coordinator = item.makeCoordinator()
        defer { withExtendedLifetime(coordinator) {} }
        let view = DndListView()
        view.model.config.itemHeight = 32
        view.dataSource = coordinator
        view.delegate = coordinator
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        window.contentView = view
        coordinator.apply(item, to: view)
        view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(view.selectedKeys, ["r1"])

        func frames() -> [String: CGRect] {
            view.layoutSubtreeIfNeeded()
            return Dictionary(uniqueKeysWithValues: view.debugFrame.rows.map { ($0.key, $0.frame) })
        }
        /// No draft open: the resting row after the last row.
        func assertResting(_ message: String, line: UInt = #line) throws {
            view.layoutSubtreeIfNeeded()
            let rest = try XCTUnwrap(view.debugFrame.trailer, message, line: line)
            let last = try XCTUnwrap(view.debugFrame.rows.last?.frame, line: line)
            XCTAssertEqual(rest.minY, last.maxY, accuracy: 0.5, message, line: line)
            XCTAssertEqual(rest.height, 32, accuracy: 0.5, message, line: line)
            XCTAssertTrue(view.trailer is DraftRest, message, line: line)
        }
        try assertResting("no draft until one is asked for: the resting row at the end")
        func editor() throws -> NSTextView { try XCTUnwrap(window.firstResponder as? NSTextView) }

        // N: below r1, over r2, nothing selected.
        XCTAssertTrue(coordinator.openDraft(view))
        XCTAssertEqual(began, ["r2"])
        XCTAssertEqual(view.selectedKeys, [])
        XCTAssertEqual(counted.last, [])
        var trailer = try XCTUnwrap(view.debugFrame.trailer)
        let r1 = try XCTUnwrap(frames()["r1"])
        let r2 = try XCTUnwrap(frames()["r2"])
        XCTAssertEqual(trailer.minY, r1.maxY, accuracy: 0.5)
        XCTAssertEqual(r2.minY, trailer.maxY, accuracy: 0.5)

        // Return: sent above r2, the title waiting over a fresh draft.
        try editor().insertText("New", replacementRange: NSRange(location: NSNotFound, length: 0))
        try editor().doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(sent, [Sent(text: "New", before: "r2", end: .returned)])
        XCTAssertEqual(try editor().string, "")
        trailer = try XCTUnwrap(view.debugFrame.trailer)
        XCTAssertEqual(trailer.height, 64, accuracy: 0.5)
        let below = try XCTUnwrap(frames()["r2"])
        XCTAssertEqual(below.minY, trailer.maxY, accuracy: 0.5)
        // The title waits on top, the fresh draft under it, after the
        // slot's resize as well.
        let field = try XCTUnwrap(editor().superview?.superview)
        let typing = view.convert(field.bounds, from: field)
        XCTAssertGreaterThanOrEqual(typing.minY, trailer.minY + 32 - 0.5)

        // It lands: its row where it waited, nothing under it moving.
        rows.insert(ItemListRow(id: "new", workspace: nil, text: "New", state: .backlog), at: 2)
        coordinator.apply(list(rows, selected: nil), to: view)
        var now = frames()
        XCTAssertEqual(try XCTUnwrap(now["new"]).minY, trailer.minY, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(now["r2"]).minY, below.minY, accuracy: 0.5)
        trailer = try XCTUnwrap(view.debugFrame.trailer)
        XCTAssertEqual(trailer.minY, try XCTUnwrap(now["new"]).maxY, accuracy: 0.5)

        // Escape with a title: sent, the draft gone, the title waiting
        // where it was until its row lands there.
        try editor().insertText("Kept", replacementRange: NSRange(location: NSNotFound, length: 0))
        try editor().doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(sent.last, Sent(text: "Kept", before: "r2", end: .escaped))
        XCTAssertFalse(window.firstResponder is NSTextView)
        let held = try XCTUnwrap(view.debugFrame.trailer)
        XCTAssertEqual(held.height, 32, accuracy: 0.5)
        rows.insert(ItemListRow(id: "kept", workspace: nil, text: "Kept", state: .backlog), at: 3)
        coordinator.apply(list(rows, selected: nil), to: view)
        now = frames()
        XCTAssertEqual(try XCTUnwrap(now["kept"]).minY, held.minY, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(now["r2"]).minY, held.maxY, accuracy: 0.5)
        try assertResting("landed: the slot rests at the end again")

        // N with nothing selected: over the first row; Return on
        // nothing ends it.
        XCTAssertTrue(coordinator.openDraft(view))
        XCTAssertEqual(began.last, "r0")
        try editor().doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(ended, [false])
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        try assertResting("ended: back to rest")

        // A press on the resting row: a draft at the end, in its place.
        let rest = try XCTUnwrap(view.debugFrame.trailer)
        let press = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        try XCTUnwrap(view.trailer).mouseDown(with: press)
        XCTAssertEqual(began.last, .some(nil))
        XCTAssertNotNil(try? editor())
        XCTAssertEqual(try XCTUnwrap(view.debugFrame.trailer).minY, rest.minY, accuracy: 0.5)
    }

    /// The toolbar's "+" (`openTop`): a draft over the first row, an
    /// Inbox's (a queue's) at its end; the first update opens nothing.
    func testPlusOpensAtTheTop() throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let rows = (0..<3).map { ItemListRow(id: "r\($0)", workspace: nil, text: "Row", state: .backlog) }
        var began: [String?] = []
        let draft = DraftCapture(
            began: { began.append($0) }, typed: { _ in }, submitted: { _, _, _ in }, ended: { _, _ in })
        func list(openTop: Int, queue: Bool) -> ItemList {
            ItemList(
                surface: Surface(list: "test"), rows: rows, selected: "r1", reorder: true,
                select: { _ in }, selectedCount: { _ in }, toggle: { _, _ in }, move: { _, _ in },
                menu: { _ in [] }, draft: draft, queue: queue, openTop: openTop)
        }
        for queue in [false, true] {
            began = []
            let first = list(openTop: 3, queue: queue)
            let coordinator = first.makeCoordinator()
            defer { withExtendedLifetime(coordinator) {} }
            let view = DndListView()
            view.model.config.itemHeight = 32
            view.dataSource = coordinator
            view.delegate = coordinator
            view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
            window.contentView = view
            coordinator.apply(first, to: view)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertEqual(began, [], "the first update opens nothing")
            coordinator.apply(list(openTop: 4, queue: queue), to: view)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertEqual(began, [queue ? nil : "r0"])
            XCTAssertEqual(view.selectedKeys, [])
            XCTAssertTrue(window.firstResponder is NSTextView)
            view.layoutSubtreeIfNeeded()
            let trailer = try XCTUnwrap(view.debugFrame.trailer)
            let firstRow = try XCTUnwrap(view.debugFrame.rows.first?.frame)
            let lastRow = try XCTUnwrap(view.debugFrame.rows.last?.frame)
            if queue {
                XCTAssertEqual(trailer.minY, lastRow.maxY, accuracy: 0.5)
            } else {
                XCTAssertEqual(trailer.maxY, firstRow.minY, accuracy: 0.5)
            }
            window.makeFirstResponder(nil)
        }
    }

    /// A log's draft (Done, `ItemList.logs`): no resting row; N opens
    /// it over the first row whatever is selected, its items at the
    /// list's end (`before` nil); Return sends, holds nothing in the
    /// slot and carries on; the row lands under the draft; ↓ past the
    /// end opens nothing.
    func testLogDraftOverTheFirstRow() throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var rows = (0..<3).map { ItemListRow(id: "r\($0)", workspace: nil, text: "Row", state: .done) }
        var began: [String?] = []
        var sent: [Sent] = []
        let draft = DraftCapture(
            began: { began.append($0) }, typed: { _ in },
            submitted: { sent.append(Sent(text: $0, before: $1, end: $2)) }, ended: { _, _ in })
        func list(_ rows: [ItemListRow], selected: String?) -> ItemList {
            ItemList(
                surface: Surface(list: "test"), rows: rows, selected: selected, reorder: false,
                select: { _ in }, selectedCount: { _ in }, toggle: { _, _ in }, move: { _, _ in },
                menu: { _ in [] }, draft: draft, logs: true)
        }
        let item = list(rows, selected: "r1")
        let coordinator = item.makeCoordinator()
        defer { withExtendedLifetime(coordinator) {} }
        let view = DndListView()
        view.model.config.itemHeight = 32
        view.dataSource = coordinator
        view.delegate = coordinator
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        window.contentView = view
        coordinator.apply(item, to: view)
        view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNil(view.debugFrame.trailer, "no resting row")
        XCTAssertFalse(coordinator.dndListNavigatePastEnd(view))
        XCTAssertNil(view.debugFrame.trailer)

        XCTAssertTrue(coordinator.openDraft(view))
        XCTAssertEqual(began, [nil])
        XCTAssertEqual(view.selectedKeys, [])
        view.layoutSubtreeIfNeeded()
        var trailer = try XCTUnwrap(view.debugFrame.trailer)
        XCTAssertEqual(trailer.maxY, try XCTUnwrap(view.debugFrame.rows.first?.frame).minY, accuracy: 0.5)

        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("Logged", replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(sent, [Sent(text: "Logged", before: nil, end: .returned)])
        XCTAssertTrue(window.firstResponder is NSTextView)
        view.layoutSubtreeIfNeeded()
        trailer = try XCTUnwrap(view.debugFrame.trailer)
        XCTAssertEqual(trailer.height, 32, accuracy: 0.5, "nothing waits in the slot")

        // It lands first, under the draft.
        rows.insert(ItemListRow(id: "new", workspace: nil, text: "Logged", state: .done), at: 0)
        coordinator.apply(list(rows, selected: nil), to: view)
        view.layoutSubtreeIfNeeded()
        trailer = try XCTUnwrap(view.debugFrame.trailer)
        XCTAssertEqual(view.debugFrame.rows.first?.key, "new")
        XCTAssertEqual(trailer.height, 32, accuracy: 0.5)
        XCTAssertEqual(
            trailer.maxY, try XCTUnwrap(view.debugFrame.rows.first?.frame).minY, accuracy: 0.5,
            "the draft stays over the first row")

        // Escape on nothing: the draft goes, no row rests, and the
        // newest row is selected.
        (window.firstResponder as? NSTextView)?.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        view.layoutSubtreeIfNeeded()
        XCTAssertNil(view.debugFrame.trailer)
        XCTAssertEqual(view.selectedKeys, ["new"])
    }
}
