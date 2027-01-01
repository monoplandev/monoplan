import AppKit
import MonoplanCore
import MonoplanMacKit
import XCTest
@testable import MonoplanMac

/// What a Calendar day's row makes is an event on that day
/// (spec/calendar-plan.md "Capture"), over a real engine on a
/// throwaway profile; a list's row still makes a task.
@MainActor
final class CalendarCaptureTests: XCTestCase {
    private func wait(_ what: String, line: UInt = #line, _ done: () -> Bool) {
        let end = Date().addingTimeInterval(10)
        while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(done(), what, line: line)
    }

    func testADaysRowMakesEvents() throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("calendar-capture-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let engine = EngineController(location: ProfileLocation(dir: dir))
        engine.start()
        wait("the engine started") { engine.calls != nil }
        let running = try XCTUnwrap(engine.runningEngine)
        defer { running.shutdown() }
        let model = MainWindowModel(engine: engine)
        let day = "2030-01-04"

        func made(_ text: String, line: UInt = #line) throws -> Item {
            var id: String?
            wait("\(text) was made", line: line) {
                id = try? running.find(query: text, limit: 5).first { $0.title == text }?.id
                return id != nil
            }
            return try running.item(workspace: nil, id: XCTUnwrap(id, line: line)).item
        }
        func submit(_ text: String, chained: Bool, when: String?) {
            model.rowSubmitted(text, workspace: nil, list: "inbox", chained: chained, click: nil, when: when)
        }

        model.rowBegan(workspace: nil, list: "inbox", when: day)
        XCTAssertEqual(model.capture?.event, true)
        submit("first", chained: true, when: day)
        // Return's next row is that day's too.
        XCTAssertEqual(model.capture?.event, true)
        submit("second", chained: false, when: day)
        // No capture on the panel: the row's own call.
        XCTAssertNil(model.capture)
        submit("third", chained: false, when: day)
        for text in ["first", "second", "third"] {
            let item = try made(text)
            XCTAssertEqual(item.when, day, text)
            XCTAssertTrue(item.event, text)
        }

        model.rowBegan(workspace: nil, list: "inbox")
        submit("plain", chained: false, when: nil)
        let plain = try made("plain")
        XCTAssertNil(plain.when)
        XCTAssertFalse(plain.event)
    }
}
