import XCTest

@testable import MonoplanMacKit

final class RepeatPartsTests: XCTestCase {
    // The two lists are the core's (`core/src/repeat.rs`).
    func testRulesReadBackAsTheyAreWritten() {
        for rule in [
            "FREQ=DAILY", "FREQ=DAILY;INTERVAL=3;UNTIL=20270630", "FREQ=WEEKLY",
            "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR", "FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,SU",
            "FREQ=MONTHLY;INTERVAL=99", "FREQ=MONTHLY;BYDAY=2TU", "FREQ=MONTHLY;BYDAY=-1FR;UNTIL=20280229",
            "FREQ=YEARLY", "FREQ=YEARLY;INTERVAL=2;BYMONTH=11;BYDAY=4TH", "FREQ=DAILY;COUNT=1",
            "FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,SU;COUNT=999",
        ] {
            XCTAssertEqual(RepeatParts(rule: rule)?.rule, rule)
        }
    }

    func testOtherRulesAreNotKnown() {
        for rule in [
            "", "FREQ=HOURLY", "FREQ=DAILY;COUNT=0", "FREQ=DAILY;COUNT=03", "FREQ=DAILY;COUNT=1000",
            "FREQ=DAILY;COUNT=3;INTERVAL=2", "FREQ=DAILY;COUNT=3;UNTIL=20270630",
            "FREQ=DAILY;UNTIL=20270630;COUNT=3", "FREQ=DAILY;INTERVAL=1", "FREQ=DAILY;INTERVAL=0",
            "FREQ=DAILY;INTERVAL=100", "FREQ=DAILY;BYDAY=MO", "FREQ=WEEKLY;BYDAY=", "FREQ=WEEKLY;BYDAY=TU,MO",
            "FREQ=WEEKLY;BYDAY=2MO", "FREQ=MONTHLY;BYDAY=MO", "FREQ=MONTHLY;BYDAY=5MO", "FREQ=MONTHLY;BYDAY=é",
            "FREQ=YEARLY;BYDAY=2TU", "FREQ=YEARLY;BYMONTH=13;BYDAY=2TU", "FREQ=DAILY;UNTIL=20270230",
            "FREQ=DAILY;UNTIL=20270630T000000Z", "FREQ=DAILY;WKST=MO", "FREQ=DAILY;",
        ] {
            XCTAssertNil(RepeatParts(rule: rule), rule)
        }
    }

    func testADraftLeavesOutWhatTheEventsOwnDaySays() {
        // A Wednesday, the second of its month.
        let day = CalDay(year: 2026, month: 9, day: 9)
        func stored(_ draft: RepeatParts) -> String { draft.stored(for: day).rule }
        XCTAssertEqual(stored(RepeatParts(unit: .week, interval: 2, days: [2])), "FREQ=WEEKLY;INTERVAL=2")
        XCTAssertEqual(stored(RepeatParts(unit: .week, days: [4, 2])), "FREQ=WEEKLY;BYDAY=WE,FR")
        XCTAssertEqual(stored(RepeatParts(unit: .week, days: [3])), "FREQ=WEEKLY;BYDAY=TH")
        // Picked under another unit, and left behind by it.
        let second = RepeatParts.NthWeekday(nth: 2, weekday: 2)
        XCTAssertEqual(stored(RepeatParts(unit: .day, days: [4], on: second, month: 9)), "FREQ=DAILY")
        XCTAssertEqual(stored(RepeatParts(unit: .month, days: [4], on: second, month: 9)), "FREQ=MONTHLY;BYDAY=2WE")
        XCTAssertEqual(stored(RepeatParts(unit: .year, on: second)), "FREQ=YEARLY;BYMONTH=9;BYDAY=2WE")
        XCTAssertEqual(stored(RepeatParts(unit: .year, month: 9, end: .count(3))), "FREQ=YEARLY;COUNT=3")
    }

    func testTheWeekdaysOfAMonthADayCanBeNamedBy() {
        func nths(_ day: Int) -> [Int] {
            RepeatParts.monthWeekdays(of: CalDay(year: 2026, month: 9, day: day)).map(\.nth)
        }
        XCTAssertEqual(nths(7), [1])
        XCTAssertEqual(nths(8), [2])
        XCTAssertEqual(nths(23), [4])
        XCTAssertEqual(nths(24), [4, -1])
        XCTAssertEqual(nths(30), [-1])
        XCTAssertEqual(RepeatParts.monthWeekdays(of: CalDay(year: 2026, month: 9, day: 30)).first?.weekday, 2)
    }
}
