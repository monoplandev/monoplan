import AppKit
import MonoplanCore
import SwiftUI
import XCTest
@testable import MonoplanMac

/// A search hit with a date and no list opens over the Calendar
/// (`MainWindowModel.open`): its row is in view, the table otherwise
/// opening on Today.
@MainActor
final class AgendaRevealTests: XCTestCase {
    /// Forty days from the 1st of January, the 11th being Today, with
    /// two items each.
    private let groups: [AgendaGroup] = (0..<40).map { n in
        let day = n < 31 ? String(format: "2030-01-%02d", n + 1) : String(format: "2030-02-%02d", n - 30)
        let rows = ["x", "y"].map { name in
            AgendaEntry(
                id: "\(name)\(n)", text: name, listId: "inbox", listName: nil, listIcon: nil, state: .todo,
                event: false, when: day, duration: nil, place: nil, assignee: nil, tone: .neutral, docId: nil,
                docName: nil, day: day, past: n < 10, showsCheck: true, spanLabel: nil, lane: .empty)
        }
        return AgendaGroup(day: day, today: n == 10, rows: rows, overdue: false)
    }

    private func table(selected: String?, reveals: Int = 0, jump: AgendaDayJump? = nil) -> AgendaTable {
        AgendaTable(
            groups: groups, selected: selected, todayJumps: 0, heading: { $0.day }, rowHeight: { _ in 24 },
            row: { AnyView(Text(verbatim: $0.text)) }, select: { _ in }, menu: { _ in [] }, reveals: reveals,
            dayJump: jump, visibleDays: { [weak self] in self?.shown.append($0) })
    }

    /// What the table said is on screen, each time it changed.
    private var shown: [ClosedRange<String>?] = []

    private func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        (view as? T) ?? view.subviews.lazy.compactMap { self.find(type, in: $0) }.first
    }

    private func open(_ view: AgendaTable) -> (NSWindow, NSHostingView<AgendaTable>) {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 400), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view)
        window.contentView = host
        settle(host)
        return (window, host)
    }

    /// Past the half second the table takes to settle on its place.
    private func settle(_ host: NSView) {
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.7))
        host.layoutSubtreeIfNeeded()
    }

    /// Line of an item: a header and two items a day.
    private func visible(_ id: String, in host: NSView) throws -> Bool {
        let table = try XCTUnwrap(find(NSTableView.self, in: host))
        let clip = try XCTUnwrap(table.enclosingScrollView).contentView.bounds
        let line = Int(id.dropFirst())! * 3 + (id.hasPrefix("x") ? 1 : 2)
        let rect = table.rect(ofRow: line)
        return rect.minY >= clip.minY && rect.maxY <= clip.maxY
    }

    func testOpensOnTheSelectedItem() throws {
        for id in ["x2", "y35"] {
            let (window, host) = open(table(selected: id))
            defer { window.close() }
            XCTAssertTrue(try visible(id, in: host), id)
            XCTAssertFalse(try visible("x10", in: host), "not on Today")
        }
    }

    func testOpensOnTodayWhenThatShowsTheItem() throws {
        let (window, host) = open(table(selected: nil))
        defer { window.close() }
        let (other, second) = open(table(selected: "y11"))
        defer { other.close() }
        func top(_ host: NSView) throws -> CGFloat {
            try XCTUnwrap(find(NSTableView.self, in: host)?.enclosingScrollView).contentView.bounds.minY
        }
        XCTAssertTrue(try visible("x10", in: host))
        XCTAssertEqual(try top(host), try top(second), accuracy: 0.5)
    }

    func testAHitWhileTheCalendarIsShown() throws {
        let (window, host) = open(table(selected: nil))
        defer { window.close() }
        // A selection alone (a click) scrolls nothing.
        host.rootView = table(selected: "y35")
        settle(host)
        XCTAssertFalse(try visible("y35", in: host))
        host.rootView = table(selected: "y35", reveals: 1)
        settle(host)
        XCTAssertTrue(try visible("y35", in: host))
    }

    /// A day picked on the mini calendar: its header at the top, the
    /// days on the way there never told.
    func testAPickedDayGoesToTheTop() throws {
        let (window, host) = open(table(selected: nil))
        defer { window.close() }
        XCTAssertEqual(shown.count, 1)
        XCTAssertEqual(shown.last??.lowerBound, "2030-01-11")
        host.rootView = table(selected: nil, jump: AgendaDayJump(serial: 1, day: "2030-01-25"))
        settle(host)
        XCTAssertEqual(shown.count, 2)
        XCTAssertEqual(shown.last??.lowerBound, "2030-01-25")
        // The same day again, after a scroll away, is a new pick.
        let scroll = try XCTUnwrap(find(NSTableView.self, in: host)?.enclosingScrollView)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 0))
        settle(host)
        XCTAssertEqual(shown.last??.lowerBound, "2030-01-01")
        host.rootView = table(selected: nil, jump: AgendaDayJump(serial: 2, day: "2030-01-25"))
        settle(host)
        XCTAssertEqual(shown.last??.lowerBound, "2030-01-25")
    }

    /// Picked from another page: the table opens there, not on Today.
    func testOpensOnAPickedDay() throws {
        let (window, _) = open(table(selected: nil, jump: AgendaDayJump(serial: 1, day: "2030-01-03")))
        defer { window.close() }
        XCTAssertEqual(shown.count, 1)
        XCTAssertEqual(shown.last??.lowerBound, "2030-01-03")
    }
}
