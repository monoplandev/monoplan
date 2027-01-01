import AppKit
import MonoplanCore
import MonoplanMacKit
import XCTest
@testable import MonoplanMac

/// The sidebar's mini calendar in the window as it is, over a real
/// engine on a throwaway profile: a day picked on it is at the top of
/// the Calendar, and the band and the underlines come back to it.
@MainActor
final class SidebarMiniCalTests: XCTestCase {
    private func wait(_ what: String, line: UInt = #line, _ done: () -> Bool) {
        let end = Date().addingTimeInterval(10)
        while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(done(), what, line: line)
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        (view as? T) ?? view.subviews.lazy.compactMap { self.find(type, in: $0) }.first
    }

    func testAPickedDayIsShownAndBanded() throws {
        _ = NSApplication.shared
        let keys = [navMiniCalShownKey, agendaHideEmptyDaysKey, agendaHidePastDaysKey]
        let defaults = UserDefaults.standard
        let before = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, before) { defaults.set(value, forKey: key) } }
        defaults.set(true, forKey: navMiniCalShownKey)
        defaults.set(false, forKey: agendaHideEmptyDaysKey)
        defaults.set(true, forKey: agendaHidePastDaysKey)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mini-cal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let engine = EngineController(location: ProfileLocation(dir: dir))
        engine.start()
        wait("the engine started") { engine.calls != nil }
        let running = try XCTUnwrap(engine.runningEngine)
        defer { running.shutdown() }

        let parts = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        let today = CalDay(year: parts.year!, month: parts.month!, day: parts.day!)
        let id = try running.addItem(workspace: nil, list: MainWindowModel.inbox, text: "party", top: false)
        try running.setWhen(workspace: nil, id: id, when: today.shifted(days: 5).stamp, duration: .keep)
        try running.setEvent(workspace: nil, id: id, event: true)

        let model = MainWindowModel(engine: engine)
        let split = MainSplitViewController(model: model)
        let window = NSWindow(contentViewController: split)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbar = split.toolbar
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 1040, height: 560))
        defer { window.close() }
        model.visible = true
        model.select(lens: .starred)
        wait("the event's day is read") { model.eventDays == [today.shifted(days: 5)] }
        window.contentView?.layoutSubtreeIfNeeded()
        let cal = try XCTUnwrap(find(MiniCalView.self, in: split.view))
        XCTAssertNil(cal.model.range)

        // From Starred, far ahead with nothing on it; then, on the
        // Calendar already, one gone by more than a year back.
        for day in [today.shifted(days: 400), today.shifted(days: -500)] {
            cal.onPick?(day)
            wait("\(day.stamp) leads the band") { cal.model.range?.lowerBound == day }
            XCTAssertEqual(model.shown.lens, .agenda)
            XCTAssertTrue(cal.model.month.sameMonth(as: day))
        }
        XCTAssertFalse(defaults.bool(forKey: agendaHidePastDaysKey), "a day gone by shows the others")

        // Left: no band, and the picked day's section goes with it.
        model.select(lens: .inbox)
        wait("no band off the Calendar") { cal.model.range == nil }
        model.select(lens: .agenda)
        wait("back on the Calendar") { model.shown.lens == .agenda && !model.agenda.isEmpty }
        XCTAssertFalse(model.agenda.contains { $0.day == today.shifted(days: 400).stamp })
    }
}
