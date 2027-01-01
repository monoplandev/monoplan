import AppKit
import MonoplanCore
import SwiftUI
import XCTest
@testable import MonoplanMac

/// Several Calendar rows selected at once, of one day only
/// (`AgendaTable.swift`), by clicks and keys in an off-screen window.
@MainActor
final class AgendaSelectTests: XCTestCase {
    private static func entry(_ id: String, _ when: String) -> AgendaEntry {
        AgendaEntry(
            id: id, text: id, listId: "inbox", listName: nil, listIcon: nil, state: .todo, event: false,
            when: when, duration: nil, place: nil, assignee: nil,
            tone: .neutral, docId: nil, docName: nil,
            day: String(when.prefix(10)), past: false, showsCheck: true, spanLabel: nil, lane: .empty)
    }

    private static func group(_ day: String, today: Bool = false, _ ids: String...) -> AgendaGroup {
        AgendaGroup(day: day, today: today, rows: ids.map { entry($0, day) })
    }

    /// Lines: 0 header, 1 p; 2 Today, 3 a, 4 b, 5 c; 6 header, 7 d, 8 e;
    /// 9 header, 10 its empty line.
    private static let days = [
        group("2026-11-22", "p"), group("2026-11-23", today: true, "a", "b", "c"),
        group("2026-11-24", "d", "e"), group("2026-11-25"),
    ]

    @MainActor
    private final class Rig {
        /// What the model holds: the last `select`.
        var selected: String?
        var rows: [String] = ["unset"]
        var menus: [[String]] = []
        var edited: [String] = []
        /// What the row a day's "+" opens said of itself.
        var drafted: [String] = []
        private var groups = AgendaSelectTests.days
        var dropped: [String] = []
        let window: NSWindow
        var host: NSHostingView<AgendaTable>!
        var table: AgendaTable.MenuTable!

        init() {
            _ = NSApplication.shared
            window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 400, height: 600), styleMask: [.titled],
                backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            host = NSHostingView(rootView: view(AgendaSelectTests.days))
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            table = Self.find(AgendaTable.MenuTable.self, in: host)!
            settle()
        }

        private func view(_ groups: [AgendaGroup]) -> AgendaTable {
            AgendaTable(
                groups: groups, selected: selected, todayJumps: 0,
                heading: { $0.day }, rowHeight: { _ in 24 },
                row: { AnyView(Text(verbatim: $0.text)) },
                select: { [weak self] in self?.selected = $0?.id },
                selectedCount: { [weak self] in self?.rows = $0.map(\.id) },
                editTitle: { [weak self] in self?.edited.append($0.id) },
                menu: { [weak self] in
                    self?.menus.append($0.map(\.id))
                    return []
                },
                reschedule: { [weak self] in
                    self?.dropped.append("\($0.map(\.id).joined(separator: " ")) -> \($1)")
                    return $0
                },
                capture: { [weak self] day in
                    ItemListCapture(
                        // As the model: the capture has the panel, and
                        // no row is its item.
                        began: {
                            self?.drafted.append("began \(day)")
                            self?.selected = nil
                            DispatchQueue.main.async { self?.redraw() }
                        },
                        typed: { _ in }, submitted: { _, _, _, _ in },
                        ended: { _, _ in self?.drafted.append("ended") },
                        settled: 0)
                })
        }

        func show(_ groups: [AgendaGroup]) {
            self.groups = groups
            redraw()
            settle()
        }

        private func redraw() { host.rootView = view(groups) }

        func settle() {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }

        static func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
            (view as? T) ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first
        }

        func point(_ row: Int) -> NSPoint {
            let rect = table.rect(ofRow: row)
            return table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
        }

        func mouse(_ type: NSEvent.EventType, _ point: NSPoint, _ flags: NSEvent.ModifierFlags = [], count: Int = 1) -> NSEvent {
            NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1)!
        }

        func click(_ row: Int, _ flags: NSEvent.ModifierFlags = [], count: Int = 1) {
            NSApp.postEvent(mouse(.leftMouseUp, point(row), flags, count: count), atStart: false)
            table.mouseDown(with: mouse(.leftMouseDown, point(row), flags, count: count))
            // A press on no item leaves its release unread: not for the
            // next press to find.
            window.discardEvents(matching: .leftMouseUp, before: nil)
        }

        func drag(_ row: Int, to end: Int) {
            NSApp.postEvent(mouse(.leftMouseDragged, point(end)), atStart: false)
            NSApp.postEvent(mouse(.leftMouseUp, point(end)), atStart: false)
            table.mouseDown(with: mouse(.leftMouseDown, point(row)))
        }

        func key(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags = []) {
            table.keyDown(with: NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!)
        }

        func up(_ flags: NSEvent.ModifierFlags = []) { key(126, "\u{F700}", flags) }
        func down(_ flags: NSEvent.ModifierFlags = []) { key(125, "\u{F701}", flags) }

        var lit: [Int] { Array(table.selectedRowIndexes) }
    }

    func testClicksBuildWithinADayAndStartAfreshOnAnother() {
        let rig = Rig()
        XCTAssertEqual(rig.rows, [], "a new table says nothing is selected")
        rig.click(3)
        XCTAssertEqual(rig.selected, "a")
        XCTAssertEqual(rig.rows, ["a"])
        rig.click(5, .shift)
        XCTAssertNil(rig.selected)
        XCTAssertEqual(rig.rows, ["a", "b", "c"])
        rig.click(4, .command)
        XCTAssertEqual(rig.rows, ["a", "c"])
        XCTAssertEqual(rig.lit, [3, 5])
        // Another day: neither ⇧ nor ⌘ reaches across.
        rig.click(8, .shift)
        XCTAssertEqual(rig.rows, ["e"])
        XCTAssertEqual(rig.selected, "e")
        rig.click(3, .command)
        XCTAssertEqual(rig.rows, ["a"])
        // A heading is no row.
        rig.click(6)
        XCTAssertEqual(rig.rows, [])
        XCTAssertNil(rig.selected)
    }

    func testAClickOnOneOfSeveralLeavesItAlone() {
        let rig = Rig()
        rig.click(3)
        rig.click(5, .shift)
        rig.click(4)
        XCTAssertEqual(rig.rows, ["b"])
        XCTAssertEqual(rig.selected, "b")
    }

    func testADoubleClickEditsTheTitle() {
        let rig = Rig()
        rig.click(3)
        XCTAssertEqual(rig.edited, [])
        rig.click(3, count: 2)
        XCTAssertEqual(rig.edited, ["a"])
        XCTAssertEqual(rig.selected, "a")
        // Not on a heading, nor while building a selection.
        rig.click(6, count: 2)
        rig.click(4, .command, count: 2)
        XCTAssertEqual(rig.edited, ["a"])
    }

    func testADaysAddKeepsTheKeyboardWithAnItemSelected() throws {
        let rig = Rig()
        rig.click(3)
        rig.show(Self.days)
        XCTAssertEqual(rig.selected, "a")
        let header = try XCTUnwrap(rig.table.view(atColumn: 0, row: 6, makeIfNecessary: true))
        try XCTUnwrap(Rig.find(NSButton.self, in: header)).performClick(nil)
        rig.settle()
        rig.settle()
        XCTAssertEqual(rig.drafted, ["began 2026-11-24"])
        XCTAssertEqual(rig.table.numberOfRows, 12, "the row is still open")
        XCTAssertTrue(rig.window.firstResponder is NSTextView)
        XCTAssertEqual(rig.lit, [])
    }

    func testKeysExtendToTheDaysEdgeAndPlainArrowsCrossIt() {
        let rig = Rig()
        // With none selected, ↓ enters at Today.
        rig.down()
        XCTAssertEqual(rig.rows, ["a"])
        for _ in 0..<4 { rig.down(.shift) }
        XCTAssertEqual(rig.rows, ["a", "b", "c"])
        rig.down()
        XCTAssertEqual(rig.rows, ["d"])
        rig.key(0, "a", .command)
        XCTAssertEqual(rig.rows, ["d", "e"])
        rig.up()
        XCTAssertEqual(rig.rows, ["c"])
        rig.up([.shift, .command])
        XCTAssertEqual(rig.rows, ["a", "b", "c"])
        rig.down(.option)
        XCTAssertEqual(rig.rows, ["c"])
        rig.up(.command)
        XCTAssertEqual(rig.rows, ["c"], "the days order the rows")
        rig.key(53, "\u{1b}")
        XCTAssertEqual(rig.rows, [])
        // ⌘A is of the selection's day: with none, nothing.
        rig.key(0, "a", .command)
        XCTAssertEqual(rig.rows, [])
    }

    func testTheMenuIsTheSelectionsOnASelectedRowOnly() {
        let rig = Rig()
        rig.click(3)
        rig.click(4, .shift)
        _ = rig.table.menu(for: rig.mouse(.rightMouseDown, rig.point(4)))
        _ = rig.table.menu(for: rig.mouse(.rightMouseDown, rig.point(7)))
        XCTAssertEqual(rig.menus, [["a", "b"], ["d"]])
        XCTAssertEqual(rig.rows, ["a", "b"])
    }

    func testADragCarriesTheSelectionWhichLandsWithIt() {
        let rig = Rig()
        rig.click(3)
        rig.click(5, .command)
        rig.drag(5, to: 10)
        XCTAssertEqual(rig.dropped, ["a c -> 2026-11-25"])
        XCTAssertEqual(rig.table.rowView(atRow: 3, makeIfNecessary: false)?.alphaValue, 0)
        XCTAssertEqual(rig.table.rowView(atRow: 4, makeIfNecessary: false)?.alphaValue, 1)
        rig.show([
            Self.group("2026-11-22", "p"), Self.group("2026-11-23", today: true, "b"),
            Self.group("2026-11-24", "d", "e"), Self.group("2026-11-25", "a", "c"),
        ])
        XCTAssertEqual(rig.rows, ["a", "c"])
        XCTAssertEqual(rig.lit, [8, 9])
        // A row outside the selection is dragged alone.
        rig.drag(3, to: 5)
        XCTAssertEqual(rig.dropped.last, "b -> 2026-11-24")
    }

    func testRowsThatChangeUnderTheSelection() {
        let rig = Rig()
        rig.click(3)
        rig.click(4, .shift)
        // One arriving between the two is not selected with them.
        rig.show([
            Self.group("2026-11-23", today: true, "a", "x", "b", "c"), Self.group("2026-11-24", "d", "e"),
        ])
        XCTAssertEqual(rig.rows, ["a", "b"])
        XCTAssertEqual(rig.lit, [1, 3])
        // One leaving the day is let go; the other stays selected.
        rig.show([Self.group("2026-11-23", today: true, "a", "x"), Self.group("2026-11-24", "b", "d", "e")])
        XCTAssertEqual(rig.rows, ["a"])
        rig.show([Self.group("2026-11-23", today: true, "x"), Self.group("2026-11-24", "b", "d", "e")])
        XCTAssertEqual(rig.rows, [])
        XCTAssertEqual(rig.lit, [])
    }
}
