import AppKit
import MonoplanCore
import MonoplanDnd
import SwiftUI
import XCTest
@testable import MonoplanMac

/// A search hit opens its item over the list it is in
/// (`MainWindowModel.open`): the row is selected and in view, however
/// far down the list it is and whatever was on screen before.
@MainActor
final class ItemListRevealTests: XCTestCase {
    private func rows(_ prefix: String) -> [ItemListRow] {
        (0..<200).map { ItemListRow(id: "\(prefix)\($0)", workspace: nil, text: "Row", state: .backlog) }
    }

    private func list(_ name: String, selected: String?, reveals: Int = 0) -> ItemList {
        ItemList(
            surface: Surface(list: name), rows: rows(name), selected: selected, reorder: true,
            select: { _ in }, toggle: { _, _ in }, move: { _, _ in }, menu: { _ in [] }, reveals: reveals)
    }

    private struct Host: View {
        /// Another pane's view, and not the same list with other rows.
        let first: ItemList?
        let second: ItemList?
        var body: some View {
            VStack(spacing: 0) {
                if let first { first } else if let second { second } else { Text(verbatim: "") }
            }
            .frame(width: 400, height: 400)
        }
    }

    private func dnd(_ view: NSView) -> DndListView? {
        (view as? DndListView) ?? view.subviews.lazy.compactMap { self.dnd($0) }.first
    }

    private func settle(_ host: NSView) {
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        // The smooth scroll, whether or not the display link ticks.
        for _ in 0..<60 { dnd(host)?.step(dt: 1.0 / 60) }
        host.layoutSubtreeIfNeeded()
    }

    private func assertShown(_ key: String, in host: NSView, line: UInt = #line) throws {
        let list = try XCTUnwrap(dnd(host), line: line)
        XCTAssertEqual(list.selectedKeys, [key], line: line)
        XCTAssertTrue(list.debugFrame.rows.contains { $0.key == key }, "not drawn", line: line)
        let top = list.debugFrame.scrollTop
        let row = CGFloat(Int(key.drop { !$0.isNumber })!) * 32
        XCTAssertGreaterThanOrEqual(row, top, "above the view", line: line)
        XCTAssertLessThanOrEqual(row + 32, top + 400, "below the view", line: line)
    }

    private func window(_ root: Host) -> (NSWindow, NSHostingView<Host>) {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 400), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: root)
        window.contentView = host
        settle(host)
        return (window, host)
    }

    func testAnotherPanesList() throws {
        let (window, host) = window(Host(first: list("a", selected: nil), second: nil))
        defer { window.close() }
        for key in ["b150", "b199"] {
            host.rootView = Host(first: list("a", selected: nil), second: nil)
            settle(host)
            host.rootView = Host(first: nil, second: list("b", selected: key))
            settle(host)
            try assertShown(key, in: host)
        }
    }

    func testAnotherListInTheSamePane() throws {
        let (window, host) = window(Host(first: list("a", selected: nil), second: nil))
        defer { window.close() }
        host.rootView = Host(first: list("b", selected: "b150"), second: nil)
        settle(host)
        try assertShown("b150", in: host)
    }

    func testTheListShown() throws {
        let (window, host) = window(Host(first: list("a", selected: nil), second: nil))
        defer { window.close() }
        host.rootView = Host(first: list("a", selected: "a150"), second: nil)
        settle(host)
        try assertShown("a150", in: host)
    }

    /// Search opens the item already selected, scrolled away from.
    func testTheSelectedRowAgain() throws {
        let (window, host) = window(Host(first: list("a", selected: "a150"), second: nil))
        defer { window.close() }
        try assertShown("a150", in: host)
        try XCTUnwrap(dnd(host)).scrollToTop()
        // Any other update leaves the scroll alone.
        host.rootView = Host(first: list("a", selected: "a150"), second: nil)
        settle(host)
        XCTAssertEqual(try XCTUnwrap(dnd(host)).debugFrame.scrollTop, -ItemList.topPad, accuracy: 0.5)
        host.rootView = Host(first: list("a", selected: "a150", reveals: 1), second: nil)
        settle(host)
        try assertShown("a150", in: host)
    }

    /// A board just made: the card in its lane, and the lane, past the
    /// window's edge, in the strip.
    func testABoardJustMade() throws {
        _ = NSApplication.shared
        let lanes = [ItemState.backlog, .done].map { state in
            BoardLane(state: state, rows: (0..<200).map {
                ItemListRow(id: "\(state)\($0)", workspace: nil, text: "Card", state: state)
            })
        }
        let board = BoardView(
            surface: Surface(list: "test"), lanes: lanes, hidden: [], selected: "done150",
            current: { lanes }, select: { _ in }, selectedCount: { _ in }, toggle: { _, _ in },
            move: { _, _, _ in }, open: [],
            capture: { _ in
                DraftCapture(began: { _ in }, typed: { _ in }, submitted: { _, _, _ in }, ended: { _, _ in })
            },
            hide: { _ in }, menu: { _ in [] })
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 400), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: AnyView(Text(verbatim: "").frame(width: 300, height: 400)))
        window.contentView = host
        settle(host)
        host.rootView = AnyView(board.frame(width: 300, height: 400))
        settle(host)
        func lists(_ view: NSView) -> [DndListView] {
            (view as? DndListView).map { [$0] } ?? view.subviews.flatMap(lists)
        }
        let done = try XCTUnwrap(lists(host).first { !$0.selectedKeys.isEmpty })
        XCTAssertEqual(done.selectedKeys, ["done150"])
        let row = try XCTUnwrap(done.debugFrame.rows.first { $0.key == "done150" }, "the card is not mounted")
        // In the lane's own coordinates.
        XCTAssertGreaterThanOrEqual(row.frame.minY, 0)
        XCTAssertLessThanOrEqual(row.frame.maxY, done.bounds.height)
        let frame = done.convert(done.bounds, to: host)
        XCTAssertGreaterThanOrEqual(frame.minX, 0, "\(frame)")
        XCTAssertLessThanOrEqual(frame.maxX, 300, "\(frame)")
    }
}
