import AppKit
import MonoplanCore
import SwiftUI
import XCTest
@testable import MonoplanMac

/// The Calendar table's day Add (`AgendaTable.swift`, "A day's Add"):
/// the "+" on a day's header, and the row it opens at the end of that
/// day, driven in an off-screen window. The keys are given to the
/// field's editor as the window would give them.
@MainActor
final class AgendaAddTests: XCTestCase {
    private func entry(_ id: String, when: String) -> AgendaEntry {
        AgendaEntry(
            id: id, text: id, listId: "inbox", listName: nil, listIcon: nil, state: .todo, event: false,
            when: when, duration: nil, place: nil, assignee: nil,
            tone: .neutral, docId: nil, docName: nil,
            day: String(when.prefix(10)), past: false, showsCheck: true, spanLabel: nil, lane: .empty)
    }

    /// Lines: 0 header (the 22nd, gone by), 1 p, 2 header (Overdue),
    /// 3 o, 4 header (today), 5 a, 6 header (the 24th), 7 c, 8 header
    /// (the 25th), 9 its empty line.
    private var groups: [AgendaGroup] {
        [
            AgendaGroup(day: "2026-11-22", today: false, rows: [entry("p", when: "2026-11-22")], overdue: false),
            AgendaGroup(day: "2026-11-23", today: false, rows: [entry("o", when: "2026-11-20")], overdue: true),
            AgendaGroup(day: "2026-11-23", today: true, rows: [entry("a", when: "2026-11-23")], overdue: false),
            AgendaGroup(day: "2026-11-24", today: false, rows: [entry("c", when: "2026-11-24")], overdue: false),
            AgendaGroup(day: "2026-11-25", today: false, rows: [], overdue: false),
        ]
    }

    private final class Rig {
        /// What the row told its owner, in order.
        var heard: [String] = []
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
                row: { AnyView(Text(verbatim: $0.text)) },
                select: { _ in }, menu: { _ in [] },
                capture: { day in
                    ItemListCapture(
                        began: { rig?.heard.append("began \(day)") },
                        typed: { rig?.heard.append("typed \($0)") },
                        submitted: { text, chained, _, _ in
                            rig?.heard.append("\(chained ? "return" : "left") \(text) on \(day)")
                        },
                        ended: { cancelled, _ in rig?.heard.append(cancelled ? "cancelled" : "ended") },
                        settled: 0)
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

        /// The "+" of the header at line `row`; nil when it has none.
        func add(row: Int) -> NSButton? {
            guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true),
                  let button = Rig.find(NSButton.self, in: cell), !button.isHidden else { return nil }
            return button
        }

        /// The editor of the row being typed into.
        var editor: NSTextView? { window.firstResponder as? NSTextView }

        func type(_ text: String) {
            editor?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        }

        func key(_ selector: Selector) {
            editor?.doCommand(by: selector)
        }

        /// Let what the table put off run.
        func settle() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            table.layoutSubtreeIfNeeded()
        }
    }

    func testADayFromTodayOnHasAnAddAndTheOthersNone() {
        let rig = Rig(groups: groups)
        XCTAssertNil(rig.add(row: 0), "a day gone by")
        XCTAssertNil(rig.add(row: 2), "Overdue")
        // Each waits for the pointer, Today's too.
        XCTAssertEqual(rig.add(row: 4)?.alphaValue, 0)
        XCTAssertEqual(rig.add(row: 6)?.alphaValue, 0)
        XCTAssertEqual(rig.add(row: 8)?.alphaValue, 0)
    }

    func testTheAddRowsPillIsAOneLineEvents() {
        let rig = Rig(groups: groups)
        rig.add(row: 6)?.performClick(nil)
        rig.settle()
        let pill = Rig.find(NSHostingView<EventPill>.self, in: rig.table)
        // An event's row draws its pill over its text, one line here.
        let line = NSHostingView(rootView: Text(verbatim: "milk")).fittingSize.height
        XCTAssertEqual(pill?.frame.height, line)
        XCTAssertEqual(pill?.frame.midY, 16)
    }

    /// The bar as drawn: the panel icon's height on one line of text,
    /// most of the row's on two.
    func testTheEventPillsDrawnHeight() throws {
        func drawn(over height: CGFloat) throws -> CGFloat {
            let host = NSHostingView(rootView: EventPill().frame(width: 14, height: height).frame(width: 14, height: 60))
            host.frame = NSRect(x: 0, y: 0, width: 14, height: 60)
            host.layoutSubtreeIfNeeded()
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let inked = (0..<image.pixelsHigh).filter {
                (image.colorAt(x: image.pixelsWide / 2, y: $0)?.alphaComponent ?? 0) > 0.2
            }
            return CGFloat(inked.count) * 60 / CGFloat(image.pixelsHigh)
        }
        XCTAssertEqual(try drawn(over: 16), 14, accuracy: 1)
        XCTAssertEqual(try drawn(over: 36), 30, accuracy: 1)
    }

    func testTheAddOpensARowAfterTheDaysLastAndReturnMakesItemsThere() {
        let rig = Rig(groups: groups)
        let rows = rig.table.numberOfRows
        rig.add(row: 6)?.performClick(nil)
        // After c, before the 25th's header.
        XCTAssertEqual(rig.table.numberOfRows, rows + 1)
        XCTAssertEqual(rig.table.rect(ofRow: 8).height, 32)
        XCTAssertNotNil(rig.editor, "the row has the keyboard")
        // The pane's ground shows through the field being typed into.
        XCTAssertEqual(rig.editor?.drawsBackground, false)
        XCTAssertEqual(rig.heard, ["began 2026-11-24"])

        rig.type("milk")
        rig.key(#selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(rig.heard.suffix(2), ["typed milk", "return milk on 2026-11-24"])
        // The row is kept for the next item.
        rig.settle()
        XCTAssertEqual(rig.table.numberOfRows, rows + 1)
        XCTAssertNotNil(rig.editor)

        rig.key(#selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(rig.heard.last, "cancelled")
        rig.settle()
        XCTAssertEqual(rig.table.numberOfRows, rows)
        XCTAssertNil(rig.editor)
    }

    func testTheRowTakesAnEmptyDaysLineAndWhatIsTypedIsMadeWhenItIsLeft() {
        let rig = Rig(groups: groups)
        let rows = rig.table.numberOfRows
        // The empty day's line is as tall as the row that takes its
        // place: nothing under it moves.
        XCTAssertEqual(rig.table.rect(ofRow: 9).height, 32)
        rig.add(row: 8)?.performClick(nil)
        XCTAssertEqual(rig.table.numberOfRows, rows)
        XCTAssertEqual(rig.table.rect(ofRow: 9).height, 32)
        XCTAssertEqual(rig.heard, ["began 2026-11-25"])

        // Another day's "+": what was typed is the first day's item.
        rig.type("eggs")
        rig.add(row: 4)?.performClick(nil)
        XCTAssertEqual(rig.heard.suffix(2), ["left eggs on 2026-11-25", "began 2026-11-23"])
        rig.settle()
        // Today's row is open, the 25th's line back.
        XCTAssertEqual(rig.table.numberOfRows, rows + 1)
        XCTAssertEqual(rig.table.rect(ofRow: 6).height, 32)
        XCTAssertNotNil(rig.editor)

        // Return on nothing ends it.
        rig.key(#selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(rig.heard.last, "ended")
        rig.settle()
        XCTAssertEqual(rig.table.numberOfRows, rows)
    }
}
