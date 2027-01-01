import AppKit
import MonoplanCore
import SwiftUI
import XCTest
@testable import MonoplanMac

/// The Calendar table's drag to reschedule (`AgendaTable.swift`), driven
/// with mouse events in an off-screen window: the press is given to the
/// view under it (a row's hosting view, which hands it up to the table),
/// and what follows it is queued first, since the table reads the rest
/// of a press itself. The rows are hosted SwiftUI, as the app's are.
@MainActor
final class AgendaDragTests: XCTestCase {
    private func entry(
        _ id: String, when: String, repeats: RepeatRule? = nil, span: AgendaSpan? = nil
    ) -> AgendaEntry {
        AgendaEntry(
            id: id, text: id, listId: "inbox", listName: nil, listIcon: nil, state: .todo, event: false,
            when: when, repeats: repeats, duration: nil, place: nil, assignee: nil,
            tone: .neutral, docId: nil, docName: nil, span: span,
            day: String(when.prefix(10)), past: false, showsCheck: true, spanLabel: nil, lane: .empty)
    }

    /// Today with rows a and b, tomorrow with c, then empty days:
    /// lines 0 header, 1 a, 2 b, 3 header, 4 c, 5 header (the 25th),
    /// 6 its empty line.
    private final class Rig {
        var dropped: [String] = []
        var selected: [String?] = []
        var pressed = 0
        let window: NSWindow
        let table: NSTableView

        init(groups: [AgendaGroup]) {
            _ = NSApplication.shared
            window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 400, height: 600), styleMask: [.titled],
                backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            var rig: Rig?
            let view = AgendaTable(
                groups: groups, selected: nil, todayJumps: 0,
                heading: { $0.day }, rowHeight: { _ in 24 },
                row: { row in
                    AnyView(HStack {
                        Button("tick") { rig?.pressed += 1 }
                        Text(verbatim: row.text)
                        Spacer()
                    })
                },
                select: { rig?.selected.append($0?.id) },
                menu: { _ in [] },
                reschedule: {
                    rig?.dropped.append("\($0.map(\.id).joined(separator: " ")) -> \($1)")
                    return $0
                })
            let host = NSHostingView(rootView: view)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            table = Rig.find(NSTableView.self, in: host)!
            table.layoutSubtreeIfNeeded()
            rig = self
        }

        static func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
            if let view = view as? T { return view }
            for sub in view.subviews {
                if let found = find(type, in: sub) { return found }
            }
            return nil
        }

        /// A point of line `row`, in the window's coordinates: its
        /// middle, `x` in from the row's left edge.
        func point(row: Int, x: CGFloat = 200) -> NSPoint {
            let rect = table.rect(ofRow: row)
            return table.convert(NSPoint(x: rect.minX + x, y: rect.midY), to: nil)
        }

        func mouse(_ type: NSEvent.EventType, at point: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }

        func escape() -> NSEvent {
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
                charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
        }

        /// Press at `start` with `rest` already waiting to be read.
        func press(at start: NSPoint, then rest: [NSEvent]) {
            for event in rest { NSApp.postEvent(event, atStart: false) }
            window.contentView?.hitTest(start)?.mouseDown(with: mouse(.leftMouseDown, at: start))
        }
    }

    /// As `Engine.calendar` shapes them: the empty days ahead are in.
    private var groups: [AgendaGroup] {
        [
            AgendaGroup(day: "2026-11-23", today: true, rows: [
                entry("a", when: "2026-11-23"), entry("b", when: "2026-11-23T09:00"),
            ]),
            AgendaGroup(day: "2026-11-24", today: false, rows: [entry("c", when: "2026-11-24")]),
        ] + Self.empty(["2026-11-25", "2026-11-26", "2026-11-27"])
    }

    private static func empty(_ days: [String]) -> [AgendaGroup] {
        days.map { AgendaGroup(day: $0, today: false, rows: []) }
    }

    func testARowLetGoOnAnotherDayIsRescheduledThere() {
        let rig = Rig(groups: groups)
        let from = rig.point(row: 1)
        let to = rig.point(row: 6)
        rig.press(at: from, then: [
            rig.mouse(.leftMouseDragged, at: NSPoint(x: from.x, y: from.y - 10)),
            rig.mouse(.leftMouseDragged, at: to),
            rig.mouse(.leftMouseUp, at: to),
        ])
        XCTAssertEqual(rig.selected, ["a"])
        XCTAssertEqual(rig.dropped, ["a -> 2026-11-25"])
        // Until its write comes back as rows, the row is not shown
        // where it was.
        XCTAssertEqual(rig.table.rowView(atRow: 1, makeIfNecessary: false)?.alphaValue, 0)
        XCTAssertEqual(rig.table.rowView(atRow: 2, makeIfNecessary: false)?.alphaValue, 1)
    }

    /// New rows are put in by taking out the lines that left and
    /// putting in the ones that came (`change(to:)`), not by a reload:
    /// the table ends with the new lines, and the selection on its item.
    func testAMovedRowChangesTheTableInPlace() {
        _ = NSApplication.shared
        func table(_ groups: [AgendaGroup]) -> AgendaTable {
            AgendaTable(
                groups: groups, selected: "a", todayJumps: 0,
                heading: { $0.day }, rowHeight: { _ in 24 },
                row: { AnyView(Text(verbatim: $0.text)) }, select: { _ in }, menu: { _ in [] })
        }
        let moved = [
            AgendaGroup(day: "2026-11-23", today: true, rows: [entry("b", when: "2026-11-23T09:00")]),
            AgendaGroup(day: "2026-11-24", today: false, rows: [entry("c", when: "2026-11-24")]),
        ] + Self.empty(["2026-11-25"]) + [
            AgendaGroup(day: "2026-11-26", today: false, rows: [entry("a", when: "2026-11-26")]),
        ] + Self.empty(["2026-11-27"])
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 600), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: table(groups))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let view = Rig.find(NSTableView.self, in: host)!
        let rows = view.numberOfRows
        XCTAssertEqual(view.selectedRow, 1)

        // a leaves today and takes the 26th's empty line's place:
        // header, b, header, c, header, empty, header, a.
        host.rootView = table(moved)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.numberOfRows, rows - 1)
        XCTAssertEqual(view.selectedRow, 7)
        XCTAssertEqual(view.rect(ofRow: 7).minY, view.rect(ofRow: 6).maxY)

        host.rootView = table(groups)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.numberOfRows, rows)
        XCTAssertEqual(view.selectedRow, 1)
    }

    /// Every occurrence of a repeating event drags, by its first day.
    func testALaterOccurrenceDragsAndItsSecondDayDoesNot() {
        func row(_ when: String, _ day: UInt32) -> AgendaEntry {
            entry("r", when: when, repeats: .weekly, span: AgendaSpan(day: day, total: 2))
        }
        // 0 header, 1 day 1, 2 header, 3 day 2, 4 header, 5 day 1, 6 header.
        let groups = [
            AgendaGroup(day: "2026-11-23", today: true, rows: [row("2026-11-23", 1)]),
            AgendaGroup(day: "2026-11-24", today: false, rows: [row("2026-11-23", 2)]),
            AgendaGroup(day: "2026-11-30", today: false, rows: [row("2026-11-30", 1)]),
        ] + Self.empty(["2026-12-01"])
        for (line, dropped) in [(5, ["r -> 2026-12-01"]), (3, [])] {
            let rig = Rig(groups: groups)
            let to = rig.point(row: 6)
            rig.press(at: rig.point(row: line), then: [
                rig.mouse(.leftMouseDragged, at: to),
                rig.mouse(.leftMouseUp, at: to),
            ])
            XCTAssertEqual(rig.dropped, dropped)
        }
    }

    /// An item opened from elsewhere (Search) is shown at its next
    /// occurrence, not at one gone by.
    func testARepeatingEventIsSelectedFromTodayOn() {
        let groups = [
            AgendaGroup(day: "2026-11-16", today: false, rows: [entry("r", when: "2026-11-16", repeats: .weekly)]),
            AgendaGroup(day: "2026-11-23", today: true, rows: []),
            AgendaGroup(day: "2026-11-30", today: false, rows: [entry("r", when: "2026-11-30", repeats: .weekly)]),
        ]
        let host = NSHostingView(rootView: AgendaTable(
            groups: groups, selected: "r", todayJumps: 0,
            heading: { $0.day }, rowHeight: { _ in 24 },
            row: { AnyView(Text(verbatim: $0.text)) }, select: { _ in }, menu: { _ in [] }))
        host.frame = NSRect(x: 0, y: 0, width: 400, height: 600)
        host.layoutSubtreeIfNeeded()
        // 0 header, 1 r, 2 header, 3 empty, 4 header, 5 r.
        XCTAssertEqual(Rig.find(NSTableView.self, in: host)?.selectedRow, 5)
    }

    func testRepeatLabelsNameTheDay() {
        let en = Locale(identifier: "en_AU")
        func label(_ rule: RepeatRule?, _ when: String) -> String { RepeatField.label(rule, when: when, locale: en) }
        XCTAssertEqual(label(.weekly, "2026-11-23T09:00"), "Every week on Monday")
        XCTAssertEqual(label(.monthly, "2026-11-22"), "Every month on the 22nd")
        XCTAssertEqual(label(nil, "2026-11-22"), "Does not repeat")
        for (rule, words) in [
            ("FREQ=YEARLY", "Every year on 22 November"),
            ("FREQ=DAILY;INTERVAL=3;COUNT=1", "Every 3 days, 1 time in total"),
            ("FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,WE;UNTIL=20270630", "Every 2 weeks on Mon and Wed, until 30 Jun 2027"),
            ("FREQ=MONTHLY;BYDAY=2TU;COUNT=10", "Every month on the second Tuesday, 10 times in total"),
            ("FREQ=YEARLY;BYMONTH=11;BYDAY=-1TH", "Every year on the last Thursday of November"),
            ("FREQ=HOURLY", "Custom repeat"),
        ] {
            XCTAssertEqual(label(.custom(rule: rule), "2026-11-22"), words)
        }
    }

    func testADaysHeaderTakesTheDropToo() {
        let rig = Rig(groups: groups)
        let from = rig.point(row: 2)
        let to = rig.point(row: 3)
        rig.press(at: from, then: [
            rig.mouse(.leftMouseDragged, at: to),
            rig.mouse(.leftMouseUp, at: to),
        ])
        XCTAssertEqual(rig.dropped, ["b -> 2026-11-24"])
    }

    func testAPressThatDoesNotTravelIsAClick() {
        let rig = Rig(groups: groups)
        let from = rig.point(row: 4)
        rig.press(at: from, then: [
            rig.mouse(.leftMouseDragged, at: NSPoint(x: from.x + 2, y: from.y + 2)),
            rig.mouse(.leftMouseUp, at: rig.point(row: 6)),
        ])
        XCTAssertEqual(rig.selected, ["c"])
        XCTAssertEqual(rig.dropped, [])
    }

    func testEscapePutsTheRowBack() {
        let rig = Rig(groups: groups)
        let from = rig.point(row: 1)
        let to = rig.point(row: 6)
        rig.press(at: from, then: [
            rig.mouse(.leftMouseDragged, at: to),
            rig.escape(),
            rig.mouse(.leftMouseDragged, at: to),
            rig.mouse(.leftMouseUp, at: to),
        ])
        XCTAssertEqual(rig.dropped, [])
    }

    func testOffThePaneNothingIsWritten() {
        let rig = Rig(groups: groups)
        let from = rig.point(row: 1)
        let off = NSPoint(x: -50, y: from.y)
        rig.press(at: from, then: [
            rig.mouse(.leftMouseDragged, at: off),
            rig.mouse(.leftMouseUp, at: off),
        ])
        XCTAssertEqual(rig.dropped, [])
    }
}
