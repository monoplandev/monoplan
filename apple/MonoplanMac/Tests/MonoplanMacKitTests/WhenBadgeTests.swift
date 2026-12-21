import Foundation
import XCTest
@testable import MonoplanMacKit

/// A row's date label, as the web's `formatWhenBadge` gives it.
final class WhenBadgeTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/London")!
        return c
    }
    /// Monday 21 December 2026, mid-afternoon.
    private var now: Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: 21, hour: 15))!
    }

    private func label(_ when: String, _ locale: String = "en_GB") -> WhenBadge.Label? {
        WhenBadge.label(
            when, now: now, labels: (today: "Today", tomorrow: "Tomorrow"), calendar: calendar,
            locale: Locale(identifier: locale))
    }

    func testTodayByNameAndFlagged() {
        XCTAssertEqual(label("2026-12-21"), WhenBadge.Label(text: "Today", today: true))
    }

    func testTodayWithItsTime() {
        XCTAssertEqual(label("2026-12-21T14:30")?.text, "Today 14:30")
    }

    func testTomorrowByName() {
        XCTAssertEqual(label("2026-12-22"), WhenBadge.Label(text: "Tomorrow", today: false))
    }

    func testThisWeekByWeekday() {
        XCTAssertEqual(label("2026-12-25")?.text, "Fri")
    }

    func testAWeekOnAsADate() {
        XCTAssertEqual(label("2026-12-28")?.text, "28 Dec")
    }

    func testPastAsADateNeverJudged() {
        XCTAssertEqual(label("2026-12-01"), WhenBadge.Label(text: "1 Dec", today: false))
    }

    func testAnotherYearCarriesIt() {
        XCTAssertEqual(label("2027-01-15")?.text, "15 Jan 2027")
    }

    func testTwelveHourDropsTheMinutesOnTheHour() {
        // The formatter sets a narrow no-break space before the marker.
        XCTAssertEqual(label("2026-12-21T15:00", "en_US")?.text, "Today 3\u{202F}PM")
        XCTAssertEqual(label("2026-12-21T15:30", "en_US")?.text, "Today 3:30\u{202F}PM")
    }

    func testTwentyFourHourKeepsThem() {
        XCTAssertEqual(label("2026-12-21T15:00")?.text, "Today 15:00")
    }

    func testNotADay() {
        XCTAssertNil(label("soon"))
    }
}
