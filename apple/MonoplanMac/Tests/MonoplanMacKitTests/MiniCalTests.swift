import XCTest
@testable import MonoplanMacKit

/// The mini calendar's model. The date cases are primavera-ui's
/// (`packages/minical/src/dates.spec.ts`); the rest follows that
/// package's `src/spec.md`.
final class MiniCalTests: XCTestCase {
    private func d(_ stamp: String) -> CalDay { CalDay(stamp: stamp)! }
    private func dec(_ day: Int) -> CalDay { CalDay(year: 2026, month: 12, day: day) }

    /// A calendar on Dec 2026 (today the 17th), on screen so it slides.
    private func sliding(month: String? = nil) -> MiniCal {
        var cal = MiniCal(today: dec(17), month: month.map(d))
        cal.canSlide = true
        return cal
    }

    // MARK: CalDay

    func testStampRoundTrips() {
        XCTAssertEqual(CalDay(year: 2026, month: 1, day: 5).stamp, "2026-01-05")
        XCTAssertEqual(d("2026-03-09"), CalDay(year: 2026, month: 3, day: 9))
        XCTAssertEqual(CalDay(stamp: "2026-11-18T09:00"), CalDay(year: 2026, month: 11, day: 18))
        XCTAssertNil(CalDay(stamp: "2026-02-30"))
        XCTAssertNil(CalDay(stamp: "2026-13-01"))
        XCTAssertNil(CalDay(stamp: "friday"))
    }

    func testOrdinalRoundTripsAndCarries() {
        XCTAssertEqual(CalDay(year: 1970, month: 1, day: 1).ordinal, 0)
        for ordinal in stride(from: -800_000, through: 800_000, by: 997) {
            XCTAssertEqual(CalDay(ordinal: ordinal).ordinal, ordinal)
        }
        XCTAssertEqual(CalDay(year: 2026, month: 13, day: 1).stamp, "2027-01-01")
        XCTAssertEqual(CalDay(year: 2026, month: 3, day: 0).stamp, "2026-02-28")
        XCTAssertEqual(CalDay(year: 2026, month: 0, day: 31).stamp, "2025-12-31")
    }

    func testWeekday() {
        XCTAssertEqual(dec(17).weekday, 4) // a Thursday
        XCTAssertEqual(dec(20).weekday, 0)
        XCTAssertEqual(d("1969-12-28").weekday, 0)
    }

    func testShiftClampsMonthAndYearSteps() {
        XCTAssertEqual(d("2026-01-31").shifted(months: 1).stamp, "2026-02-28")
        XCTAssertEqual(d("2026-03-31").shifted(months: -1).stamp, "2026-02-28")
        XCTAssertEqual(d("2028-02-29").shifted(years: 1).stamp, "2029-02-28")
        XCTAssertEqual(d("2026-12-31").shifted(days: 1).stamp, "2027-01-01")
        XCTAssertEqual(d("2026-03-01").shifted(days: -7).stamp, "2026-02-22")
        XCTAssertEqual(d("2026-12-15").shifted(months: 1).stamp, "2027-01-15")
    }

    // MARK: Dates

    func testDaysIntoWeek() {
        XCTAssertEqual(MiniCal.daysIntoWeek(dec(17), weekStart: 1), 3)
        XCTAssertEqual(MiniCal.daysIntoWeek(dec(17), weekStart: 0), 4)
        XCTAssertEqual(MiniCal.daysIntoWeek(dec(20), weekStart: 1), 6)
    }

    func testMonthWeeks() {
        // Dec 2026 starts on a Tuesday.
        let weeks = MiniCal.monthWeeks(dec(17), weekStart: 1, fixedWeeks: false)
        XCTAssertEqual(weeks.count, 5)
        XCTAssertEqual(weeks[0].stamp, "2026-11-30")
        XCTAssertEqual(weeks[4].shifted(days: 6).stamp, "2027-01-03")
        // Feb 2026: exactly four Sun to Sat weeks.
        XCTAssertEqual(MiniCal.monthWeeks(d("2026-02-01"), weekStart: 0, fixedWeeks: false).count, 4)
        let fixed = MiniCal.monthWeeks(d("2026-02-01"), weekStart: 0, fixedWeeks: true)
        XCTAssertEqual(fixed.count, 6)
        XCTAssertEqual(fixed[0].stamp, "2026-02-01")
        XCTAssertEqual(fixed[5].shifted(days: 6).stamp, "2026-03-14")
        for weekStart in [0, 1, 6] {
            for week in MiniCal.monthWeeks(d("2026-08-01"), weekStart: weekStart, fixedWeeks: true) {
                XCTAssertEqual(week.weekday, weekStart)
            }
        }
    }

    func testWeeksBetween() {
        XCTAssertEqual(MiniCal.weeksBetween(d("2026-11-30"), d("2026-12-28")), 4)
        XCTAssertEqual(MiniCal.weeksBetween(d("2026-12-28"), d("2026-11-30")), -4)
        XCTAssertEqual(MiniCal.weeksBetween(d("2026-01-05"), d("2027-01-04")), 52)
    }

    func testNearestEnabledDay() {
        // Enabled from the 10th to the 20th of Dec 2026.
        let outsideSpan: (CalDay) -> Bool = { $0 < self.dec(10) || $0 > self.dec(20) }
        let weekend: (CalDay) -> Bool = { $0.weekday == 0 || $0.weekday == 6 }
        func land(_ from: CalDay, _ to: CalDay, _ off: (CalDay) -> Bool, onward: Bool = true) -> String? {
            MiniCal.nearestEnabledDay(from: from, target: to, onward: onward, isDisabled: off)?.stamp
        }
        XCTAssertEqual(land(dec(12), dec(13), outsideSpan), "2026-12-13")
        XCTAssertEqual(land(dec(18), dec(19), weekend), "2026-12-21") // Fri -> Sat, lands on Mon
        XCTAssertEqual(land(dec(21), dec(20), weekend), "2026-12-18") // Mon -> Sun, lands on Fri
        XCTAssertNil(land(dec(20), dec(21), outsideSpan))
        XCTAssertNil(land(dec(10), dec(3), outsideSpan))
        XCTAssertEqual(land(dec(15), d("2027-01-15"), outsideSpan), "2026-12-20")
        XCTAssertEqual(land(dec(15), d("2026-11-15"), outsideSpan), "2026-12-10")
        XCTAssertEqual(land(dec(2), dec(3), outsideSpan), "2026-12-10")
        XCTAssertEqual(land(dec(17), dec(14), weekend, onward: false), "2026-12-14")
        XCTAssertEqual(land(dec(17), dec(20), weekend, onward: false), "2026-12-18")
        XCTAssertNil(land(dec(18), dec(20), weekend, onward: false))
    }

    // MARK: Month & focus

    func testOpensOnTodayOrTheMonthsFirstDay() {
        let here = MiniCal(today: dec(17))
        XCTAssertEqual(here.month, dec(1))
        XCTAssertEqual(here.focusedDay, dec(17))
        XCTAssertEqual(here.rows.count, 6)
        XCTAssertEqual(here.rows[0].stamp, "2026-11-30")
        let away = MiniCal(today: dec(17), month: d("2027-03-20"))
        XCTAssertEqual(away.focusedDay.stamp, "2027-03-01")
    }

    func testPagingCarriesTheFocusedDayClamped() {
        var cal = MiniCal(today: d("2026-01-31"))
        cal.page(by: 1)
        XCTAssertEqual(cal.month.stamp, "2026-02-01")
        XCTAssertEqual(cal.focusedDay.stamp, "2026-02-28")
        XCTAssertEqual(cal.monthSerial, 1)
    }

    func testSelectingFollowsAndFocuses() {
        var cal = MiniCal(today: dec(17))
        cal.setSelectedDay(d("2027-02-10"))
        XCTAssertEqual(cal.month.stamp, "2027-02-01")
        XCTAssertEqual(cal.focusedDay.stamp, "2027-02-10")
        XCTAssertTrue(cal.marks(d("2027-02-10")).selected)
        cal.setSelectedDay(nil)
        XCTAssertEqual(cal.month.stamp, "2027-02-01")
    }

    func testPreviewPagesAwayAndBack() {
        var cal = MiniCal(today: dec(17))
        cal.setPreviewDay(d("2027-03-05"))
        XCTAssertEqual(cal.month.stamp, "2027-03-01")
        cal.setPreviewDay(d("2027-05-05"))
        XCTAssertEqual(cal.month.stamp, "2027-05-01")
        cal.setPreviewDay(nil)
        XCTAssertEqual(cal.month, dec(1))
        XCTAssertEqual(cal.focusedDay, dec(17))
    }

    func testPreviewStaysPutOnceTheMonthWasChangedByHand() {
        var cal = MiniCal(today: dec(17))
        cal.setPreviewDay(d("2027-03-05"))
        cal.page(by: 1)
        cal.setPreviewDay(nil)
        XCTAssertEqual(cal.month.stamp, "2027-04-01")
    }

    func testRangePagesOnlyWhenItsFirstDayMoves() {
        var cal = MiniCal(today: dec(17))
        cal.setRange(start: d("2027-01-11"), end: d("2027-01-18"))
        XCTAssertEqual(cal.month.stamp, "2027-01-01")
        XCTAssertTrue(cal.marks(d("2027-01-11")).rangeStart)
        XCTAssertTrue(cal.marks(d("2027-01-17")).rangeEnd)
        XCTAssertFalse(cal.marks(d("2027-01-18")).inRange)
        cal.page(by: -1)
        cal.setRange(start: d("2027-01-11"), end: d("2027-01-25"))
        XCTAssertEqual(cal.month, dec(1))
        // Today's week gives way to the range's band.
        XCTAssertFalse(cal.isCurrentWeek(dec(14)))
        cal.clearRange()
        XCTAssertTrue(cal.isCurrentWeek(dec(14)))
        XCTAssertFalse(cal.isCurrentWeek(dec(21)))
    }

    func testPickPagesToASpillOverDay() {
        var cal = MiniCal(today: dec(17))
        XCTAssertTrue(cal.marks(d("2027-01-02")).outside)
        XCTAssertTrue(cal.pick(d("2027-01-02")))
        XCTAssertEqual(cal.month.stamp, "2027-01-01")
        XCTAssertEqual(cal.focusedDay.stamp, "2027-01-02")
    }

    func testKeysMoveTheFocusedDay() {
        var cal = MiniCal(today: dec(17))
        XCTAssertTrue(cal.move(.right))
        XCTAssertEqual(cal.focusedDay, dec(18))
        XCTAssertTrue(cal.move(.up))
        XCTAssertEqual(cal.focusedDay, dec(11))
        XCTAssertTrue(cal.move(.home))
        XCTAssertEqual(cal.focusedDay, dec(7))
        XCTAssertTrue(cal.move(.end))
        XCTAssertEqual(cal.focusedDay, dec(13))
        XCTAssertTrue(cal.move(.pageDown))
        XCTAssertEqual(cal.focusedDay.stamp, "2027-01-13")
        XCTAssertEqual(cal.month.stamp, "2027-01-01")
        XCTAssertTrue(cal.move(.yearUp))
        XCTAssertEqual(cal.focusedDay.stamp, "2026-01-13")
    }

    func testDisabledDays() {
        var cal = MiniCal(today: dec(17))
        let first = dec(10), last = dec(20)
        cal.setDisabledDays { $0 < first || $0 > last }
        XCTAssertFalse(cal.pick(dec(5)))
        XCTAssertEqual(cal.focusedDay, dec(17))
        XCTAssertTrue(cal.marks(dec(5)).disabled)
        // Page Down past the end of the span lands on its last day.
        XCTAssertTrue(cal.move(.pageDown))
        XCTAssertEqual(cal.focusedDay, dec(20))
        XCTAssertFalse(cal.move(.right))
        // Paging carries the focused day into a month with none enabled:
        // it stays where paging put it.
        cal.page(by: 1)
        XCTAssertEqual(cal.focusedDay.stamp, "2027-01-20")
        // Disabling the focused day moves it to the nearest enabled one.
        var other = MiniCal(today: dec(17))
        other.setDisabledDays { $0 > self.dec(12) }
        XCTAssertEqual(other.focusedDay, dec(12))
    }

    // MARK: Sliding

    func testNoSlideBeforeItIsOnScreen() {
        var cal = MiniCal(today: dec(17))
        cal.page(by: 1)
        XCTAssertNil(cal.slide)
        XCTAssertEqual(cal.rows.count, 6)
        XCTAssertEqual(cal.rows[0].stamp, "2026-12-28")
    }

    func testAMonthOnSlidesThroughTheSharedWeeks() {
        var cal = sliding()
        cal.page(by: 1)
        // Dec's rows start 30 Nov, Jan's 28 Dec: four weeks on, ten held.
        XCTAssertEqual(cal.slide, MiniCal.Slide(from: 0, to: 4 * MiniCal.rowHeight))
        XCTAssertEqual(cal.rows.count, 10)
        XCTAssertEqual(cal.rows.first?.stamp, "2026-11-30")
        XCTAssertEqual(cal.rows.last?.stamp, "2027-02-01")
        XCTAssertEqual(cal.slideSerial, 1)
        cal.settle()
        XCTAssertNil(cal.slide)
        XCTAssertEqual(cal.offset, 0)
        XCTAssertEqual(cal.rows, MiniCal.monthWeeks(d("2027-01-01"), weekStart: 1, fixedWeeks: true))
    }

    func testAMonthBackSlidesDownFromAbove() {
        var cal = sliding()
        cal.page(by: -1)
        // Nov's rows start 26 Oct: five weeks back.
        XCTAssertEqual(cal.slide, MiniCal.Slide(from: 5 * MiniCal.rowHeight, to: 0))
        XCTAssertEqual(cal.rows.first?.stamp, "2026-10-26")
        XCTAssertEqual(cal.rows.count, 11)
    }

    func testSameWeeksDoNotSlide() {
        var cal = sliding()
        cal.setMonth(dec(25))
        XCTAssertNil(cal.slide)
        XCTAssertEqual(cal.slideSerial, 0)
    }

    func testTurningBackMidSlideGoesBackOverTheSameWeeks() {
        var cal = sliding()
        cal.page(by: 1)
        let held = cal.rows
        cal.offset = 60
        cal.page(by: -1)
        XCTAssertEqual(cal.slide, MiniCal.Slide(from: 60, to: 0))
        XCTAssertEqual(cal.rows, held)
        XCTAssertEqual(cal.slideSerial, 2)
    }

    func testRetargetingMidSlideStartsFromWhereTheWeeksAre() {
        var cal = sliding()
        cal.page(by: 1)
        cal.offset = 60 // 2 rows and 8 points in
        cal.page(by: 1)
        // On screen: the rows from 14 Dec. Feb's rows start 1 Feb, seven weeks on.
        XCTAssertEqual(cal.rows.first?.stamp, "2026-12-14")
        XCTAssertEqual(cal.slide, MiniCal.Slide(from: 8, to: 7 * MiniCal.rowHeight))
        XCTAssertEqual(cal.rows.last?.stamp, "2027-03-08")
    }

    func testAFarMoveSkipsTheWeeksBetween() {
        var cal = sliding()
        cal.setMonth(d("2028-06-15"))
        XCTAssertEqual(cal.rows.count, 12)
        XCTAssertEqual(cal.rows[0].stamp, "2026-11-30")
        XCTAssertEqual(cal.rows[6].stamp, "2028-05-29")
        XCTAssertEqual(cal.slide, MiniCal.Slide(from: 0, to: 6 * MiniCal.rowHeight))
        cal.settle()
        // Back again: the earlier month comes in above.
        cal.setMonth(dec(1))
        XCTAssertEqual(cal.rows[0].stamp, "2026-11-30")
        XCTAssertEqual(cal.rows[6].stamp, "2028-05-29")
        XCTAssertEqual(cal.slide, MiniCal.Slide(from: 6 * MiniCal.rowHeight, to: 0))
    }

    func testWithoutFixedWeeksTheViewportFollowsTheMonth() {
        var cal = MiniCal(today: d("2026-02-10"), weekStart: 0, fixedWeeks: false)
        XCTAssertEqual(cal.viewRows, 4)
        cal.canSlide = true
        cal.page(by: 1)
        XCTAssertEqual(cal.viewRows, 5)
        XCTAssertEqual(cal.slide, MiniCal.Slide(from: 0, to: 4 * MiniCal.rowHeight))
    }

    // MARK: Easing

    func testSlideEase() {
        XCTAssertEqual(MiniCal.slideEase(0), 0)
        XCTAssertEqual(MiniCal.slideEase(1), 1)
        XCTAssertEqual(MiniCal.slideEase(-1), 0)
        // A linear curve is the identity.
        XCTAssertEqual(MiniCal.cubicBezier(x1: 0.25, y1: 0.25, x2: 0.75, y2: 0.75, at: 0.3), 0.3, accuracy: 1e-6)
        // Fast out, slow in: well past half way at a quarter of the time.
        XCTAssertGreaterThan(MiniCal.slideEase(0.25), 0.7)
        var last = 0.0
        for step in 1...20 {
            let y = MiniCal.slideEase(Double(step) / 20)
            XCTAssertGreaterThanOrEqual(y, last)
            last = y
        }
    }

    func testEventDaysAreMarkedAndTurnNoPage() {
        var cal = MiniCal(today: dec(17))
        cal.setEventDays([dec(3), d("2027-02-01")])
        XCTAssertTrue(cal.marks(dec(3)).event)
        XCTAssertFalse(cal.marks(dec(4)).event)
        XCTAssertEqual(cal.month, dec(1))
    }
}
