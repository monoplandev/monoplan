import XCTest
@testable import MonoplanMacKit

final class RemindersTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Madrid")!
        return calendar
    }()

    private func at(_ when: String) -> Date { Agenda.start(of: when, calendar: calendar)! }

    private func source(_ id: String, _ when: String) -> ReminderSource {
        ReminderSource(docId: "d", itemId: id, listId: "inbox", title: id, when: when)
    }

    private func clock(_ reminder: PlannedReminder) -> String {
        String(format: "%02d:%02d", reminder.fire.hour!, reminder.fire.minute!)
    }

    func testNothingIsPlannedUntilTurnedOn() {
        XCTAssertEqual(ReminderSetting.defaultValue, .off)
        let plan = Reminders.plan(
            [source("task", "2026-12-01T14:30"), source("event", "2026-12-01T18:00")],
            setting: .off, now: at("2026-12-01T12:00"), calendar: calendar
        )
        XCTAssertTrue(plan.isEmpty)
    }

    func testTheOneSettingGivesEveryItemItsLead() {
        let sources = [source("task", "2026-12-01T14:30"), source("event", "2026-12-01T18:00")]
        let now = at("2026-12-01T12:00")
        let atTime = Reminders.plan(sources, setting: .atTime, now: now, calendar: calendar)
        XCTAssertEqual(atTime.map(\.itemId), ["task", "event"])
        XCTAssertEqual(atTime.map(clock), ["14:30", "18:00"])
        XCTAssertEqual(atTime.map(\.lead), [0, 0])
        XCTAssertNil(atTime[0].fire.timeZone)
        let ahead = Reminders.plan(sources, setting: .tenMinutes, now: now, calendar: calendar)
        XCTAssertEqual(ahead.map(clock), ["14:20", "17:50"])
        XCTAssertEqual(ahead.map(\.lead), [10, 10])
    }

    func testAFiringTimeGoneByIsLeftOutAndAllDayNeverFires() {
        let sources = [
            // Starts in five minutes: its ten-minute reminder is over.
            source("soon", "2026-12-01T12:05"),
            source("now", "2026-12-01T12:00"),
            source("all-day", "2026-12-02"),
            source("next", "2026-12-01T12:11"),
        ]
        let now = at("2026-12-01T12:00")
        XCTAssertEqual(
            Reminders.plan(sources, setting: .tenMinutes, now: now, calendar: calendar).map(\.itemId), ["next"]
        )
        XCTAssertEqual(
            Reminders.plan(sources, setting: .atTime, now: now, calendar: calendar).map(\.itemId), ["soon", "next"]
        )
    }

    func testOrderIsByFiringTimeAndTheFurthestAreCut() {
        let plan = Reminders.plan(
            [
                source("later", "2026-12-01T13:05"),
                source("sooner", "2026-12-01T13:00"),
                source("far", "2026-12-09T09:00"),
            ],
            setting: .atTime, now: at("2026-12-01T12:00"), calendar: calendar, limit: 2
        )
        XCTAssertEqual(plan.map(\.itemId), ["sooner", "later"])
    }

    func testALeadCrossesMidnight() {
        let plan = Reminders.plan(
            [source("event", "2026-12-02T00:05")],
            setting: .tenMinutes, now: at("2026-12-01T12:00"), calendar: calendar
        )
        XCTAssertEqual(plan.first?.fire.day, 1)
        // The start it names is the day after: "Tomorrow at 00:05".
        XCTAssertEqual(plan.first?.start.day, 2)
        XCTAssertEqual(plan.first?.start.hour, 0)
        XCTAssertEqual(plan.first?.start.minute, 5)
        XCTAssertEqual(plan.map(clock), ["23:55"])
    }

    func testAReminderAheadIsSpentOnceItsItemStarts() {
        let delivered = at("2026-12-01T12:50")
        XCTAssertFalse(Reminders.spent(delivered: delivered, lead: 10, now: at("2026-12-01T12:59")))
        XCTAssertTrue(Reminders.spent(delivered: delivered, lead: 10, now: at("2026-12-01T13:00")))
        // At the time: nothing in it ages.
        XCTAssertFalse(Reminders.spent(delivered: delivered, lead: 0, now: at("2026-12-02T12:50")))
    }

    func testTheSettingLoadsFromDefaultsAndFallsBackWhenAbsentOrUnknown() {
        let suite = "RemindersTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(ReminderSetting.load(from: defaults), .off)
        defaults.set("10", forKey: ReminderSetting.key)
        XCTAssertEqual(ReminderSetting.load(from: defaults), .tenMinutes)
        defaults.set("0", forKey: ReminderSetting.key)
        XCTAssertEqual(ReminderSetting.load(from: defaults), .atTime)
        defaults.set("nonsense", forKey: ReminderSetting.key)
        XCTAssertEqual(ReminderSetting.load(from: defaults), .off)
    }
}
