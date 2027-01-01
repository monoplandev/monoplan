// The mini calendar's model: primavera-ui's `@primavera-ui/minical`
// (`packages/minical/src/minical.ts` and `dates.ts`; the contract is
// that package's `src/spec.md`) without its DOM. A month at a glance
// whose weeks are one continuous run of days: changing month slides the
// weeks rather than swapping the grid. This half is the state and the
// arithmetic (which month, which day the keys are on, the marks, what a
// slide holds and how far it travels); the view that draws it and runs
// the slide's clock is `MiniCalView` in the Mac app.
//
// Not ported: the collapsed header (the pickers never show it).

import Foundation

/// A calendar day in the proleptic Gregorian calendar: no time of day,
/// no time zone, so no clock change can move it.
public struct CalDay: Hashable, Comparable, Sendable {
    public let year: Int
    /// 1 to 12.
    public let month: Int
    public let day: Int

    /// Out-of-range months and days carry, as JavaScript's `Date`:
    /// month 13 is next January, day 0 the last of the month before.
    public init(year: Int, month: Int, day: Int) {
        let months = year * 12 + (month - 1)
        let y = Self.floorDiv(months, 12)
        let m = months - y * 12 + 1
        self.init(ordinal: Self.ordinal(year: y, month: m, day: 1) + day - 1)
    }

    /// Days since 1970-01-01.
    public init(ordinal: Int) {
        let z = ordinal + 719_468
        let era = Self.floorDiv(z, 146_097)
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let m = mp < 10 ? mp + 3 : mp - 9
        year = yoe + era * 400 + (m <= 2 ? 1 : 0)
        month = m
        day = doy - (153 * mp + 2) / 5 + 1
    }

    /// From `YYYY-MM-DD`, or the start of anything longer (a `when`).
    public init?(stamp: String) {
        let parts = stamp.prefix(10).split(separator: "-", omittingEmptySubsequences: false)
        guard stamp.count >= 10, parts.count == 3,
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]),
              (1...12).contains(m), (1...Self.daysInMonth(year: y, month: m)).contains(d)
        else { return nil }
        year = y
        month = m
        day = d
    }

    /// `YYYY-MM-DD`.
    public var stamp: String { String(format: "%04d-%02d-%02d", year, month, day) }

    public var ordinal: Int { Self.ordinal(year: year, month: month, day: day) }

    /// 0 (Sunday) to 6.
    public var weekday: Int { Self.floorMod(ordinal + 4, 7) }

    public var startOfMonth: CalDay { CalDay(year: year, month: month, day: 1) }

    public func sameMonth(as other: CalDay) -> Bool { year == other.year && month == other.month }

    /// Moved by whole years, months, days. A month or year step clamps
    /// the day to the target month's length (31 Jan + 1 month is 28 /
    /// 29 Feb, 29 Feb + 1 year is 28 Feb).
    public func shifted(years: Int = 0, months: Int = 0, days: Int = 0) -> CalDay {
        guard years != 0 || months != 0 else { return CalDay(ordinal: ordinal + days) }
        let first = CalDay(year: year + years, month: month + months, day: 1)
        let length = Self.daysInMonth(year: first.year, month: first.month)
        return CalDay(ordinal: first.ordinal + min(length, day + days) - 1)
    }

    public static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 2: return year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) ? 29 : 28
        case 4, 6, 9, 11: return 30
        default: return 31
        }
    }

    public static func < (a: CalDay, b: CalDay) -> Bool { a.ordinal < b.ordinal }

    private static func ordinal(year: Int, month: Int, day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = floorDiv(y, 400)
        let yoe = y - era * 400
        let doy = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        return era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719_468
    }

    private static func floorDiv(_ a: Int, _ b: Int) -> Int { Int((Double(a) / Double(b)).rounded(.down)) }
    private static func floorMod(_ a: Int, _ b: Int) -> Int { a - floorDiv(a, b) * b }
}

/// A key the grid answers to (the spec's "Interaction" table).
public enum MiniCalKey: Sendable {
    case left, right, up, down
    /// The start / end of the week.
    case home, end
    /// A month.
    case pageUp, pageDown
    /// A year (Shift + Page Up / Down).
    case yearUp, yearDown
}

public struct MiniCal {
    /// Height of a week row. The slide's distances are in these.
    public static let rowHeight = 26.0
    /// How long a slide between months takes.
    public static let slideSeconds = 0.26
    /// A move of up to this many weeks slides through every week on the
    /// way. A longer one (a year, a jump to a far date) slides the new
    /// month in straight after the old, skipping the weeks between.
    public static let maxSlideWeeks = 14

    /// How one day is marked.
    public struct Marks: Equatable, Sendable {
        public var today = false
        public var marked = false
        public var selected = false
        public var preview = false
        /// A spill-over day from the month before or after.
        public var outside = false
        public var disabled = false
        /// The day the keys are on.
        public var focused = false
        public var inRange = false
        public var rangeStart = false
        public var rangeEnd = false
        /// Something is on it: its number is underlined.
        public var event = false
    }

    /// A slide under way: points of the strip above the viewport's top
    /// edge at its start and at its end.
    public struct Slide: Equatable, Sendable {
        public let from: Double
        public let to: Double
    }

    /// First day of the week, 0 (Sunday) to 6.
    public let weekStart: Int
    /// Always six weeks, so the height holds as months page by.
    public let fixedWeeks: Bool
    /// The view keeps this current (midnight, wake from sleep).
    public var today: CalDay
    /// The first day of the month shown.
    public private(set) var month: CalDay
    /// The one day the arrow keys move.
    public private(set) var focusedDay: CalDay
    public private(set) var markedDay: CalDay?
    public private(set) var selectedDay: CalDay?
    public private(set) var previewDay: CalDay?
    public private(set) var range: ClosedRange<CalDay>?
    public private(set) var eventDays: Set<CalDay> = []
    public private(set) var isDisabled: ((CalDay) -> Bool)?

    /// The first days of the week rows in the strip, top to bottom: the
    /// month's own at rest, and during a slide those of the month being
    /// left as well.
    public private(set) var rows: [CalDay] = []
    /// Week rows the viewport is tall.
    public private(set) var viewRows = 0
    /// Non-nil from a month change that slides until `settle()`.
    public private(set) var slide: Slide?
    /// Goes up with every new slide, a retarget mid-slide included.
    public private(set) var slideSerial = 0
    /// Goes up whenever the month shown changes.
    public private(set) var monthSerial = 0
    /// Points of the strip above the viewport's top edge. The view
    /// writes it on every frame of a slide, so a change mid-slide plans
    /// from where the weeks are.
    public var offset = 0.0
    /// Whether a month change may slide: the view is on screen and the
    /// user hasn't asked for less motion. False before it is shown.
    public var canSlide = false

    /// Whether `rows` is one unbroken run of weeks.
    private var contiguous = true
    /// The weeks the viewport is on, or heading to.
    private var window: [CalDay] = []
    /// Where the calendar was before a preview paged it away.
    private var previewReturn: (month: CalDay, focusedDay: CalDay)?

    /// `month`: any day in the month to show first; today's if nil.
    public init(today: CalDay, month: CalDay? = nil, weekStart: Int = 1, fixedWeeks: Bool = true) {
        precondition((0...6).contains(weekStart), "weekStart must be 0 to 6")
        self.today = today
        self.weekStart = weekStart
        self.fixedWeeks = fixedWeeks
        let first = (month ?? today).startOfMonth
        self.month = first
        // Today when its month is the one shown, else the month's first day.
        focusedDay = today.sameMonth(as: first) ? today : first
        layout(animate: false)
    }

    // MARK: API

    /// Shows the month `day` falls in.
    public mutating func setMonth(_ day: CalDay) { showMonth(day) }

    /// A ring on a day that is related but not selected, paging to its
    /// month. Nil clears it and leaves the month where it is.
    public mutating func setMarkedDay(_ day: CalDay?) {
        guard day != markedDay else { return }
        markedDay = day
        if let day { reveal(day) }
    }

    /// The chosen day, filled: pages to its month and makes it the
    /// focused day. Nil clears it and leaves the month where it is.
    /// Picking a day doesn't select it: the host decides, and calls this.
    public mutating func setSelectedDay(_ day: CalDay?) {
        guard day != selectedDay else { return }
        selectedDay = day
        if let day {
            focusedDay = day
            reveal(day)
        }
    }

    /// A day shown in passing (the date a suggestion would set), paging
    /// to its month. Nil clears it and pages back to where the calendar
    /// was before previews took it away, unless the month has been
    /// changed since by any other means.
    public mutating func setPreviewDay(_ day: CalDay?) {
        guard day != previewDay else { return }
        previewDay = day
        if let day {
            if !day.sameMonth(as: month) {
                let back = previewReturn ?? (month, focusedDay)
                showMonth(day)
                previewReturn = back
            }
        } else if let back = previewReturn {
            focusedDay = back.focusedDay
            showMonth(back.month)
        }
    }

    /// Days it returns true for are dimmed, can't be picked and are
    /// skipped by the keys; nil enables every day. Called often: keep
    /// it cheap.
    public mutating func setDisabledDays(_ isDisabled: ((CalDay) -> Bool)?) {
        self.isDisabled = isDisabled
        settleFocus()
    }

    /// Shades `start` up to (not including) `end` as one band; nil
    /// clears it. When the band's first day changes to one outside the
    /// month shown, pages to its month.
    public mutating func setRange(start: CalDay, end: CalDay) {
        let previous = range?.lowerBound
        let last = end.shifted(days: -1)
        range = start...max(start, last)
        if start != previous { reveal(start) }
    }

    public mutating func clearRange() { range = nil }

    /// The days to underline; the month stays where it is.
    public mutating func setEventDays(_ days: Set<CalDay>) { eventDays = days }

    /// The paging buttons: a month back or on.
    public mutating func page(by months: Int) { showMonth(month.shifted(months: months)) }

    /// The today button: back to this month, the keys on today.
    public mutating func showToday() {
        focusedDay = today
        showMonth(today)
    }

    /// A click on `day`. False for a disabled one, which does nothing;
    /// else the keys move to it, a spill-over day pages to its month,
    /// and the host is to be told of the pick.
    public mutating func pick(_ day: CalDay) -> Bool {
        guard !disabled(day) else { return false }
        moveFocus(day)
        return true
    }

    /// Moves the focused day, skipping disabled days, paging when it
    /// leaves the month shown. False when there is nowhere enabled to go.
    public mutating func move(_ key: MiniCalKey) -> Bool {
        let day = focusedDay
        let target: CalDay
        var withinWeek = false
        switch key {
        case .left: target = day.shifted(days: -1)
        case .right: target = day.shifted(days: 1)
        case .up: target = day.shifted(days: -7)
        case .down: target = day.shifted(days: 7)
        case .home:
            target = day.shifted(days: -Self.daysIntoWeek(day, weekStart: weekStart))
            withinWeek = true
        case .end:
            target = day.shifted(days: 6 - Self.daysIntoWeek(day, weekStart: weekStart))
            withinWeek = true
        case .pageUp: target = day.shifted(months: -1)
        case .pageDown: target = day.shifted(months: 1)
        case .yearUp: target = day.shifted(years: -1)
        case .yearDown: target = day.shifted(years: 1)
        }
        guard let to = Self.nearestEnabledDay(from: day, target: target, onward: !withinWeek, isDisabled: disabled)
        else { return false }
        moveFocus(to)
        return true
    }

    /// The slide has landed: the strip holds the month's weeks alone.
    public mutating func settle() {
        slide = nil
        rows = window
        contiguous = true
        offset = 0
    }

    // MARK: Reading

    public func disabled(_ day: CalDay) -> Bool { isDisabled?(day) ?? false }

    public func marks(_ day: CalDay) -> Marks {
        var marks = Marks()
        marks.today = day == today
        marks.marked = day == markedDay
        marks.selected = day == selectedDay
        marks.preview = day == previewDay
        marks.outside = !day.sameMonth(as: month)
        marks.disabled = disabled(day)
        marks.focused = day == focusedDay
        marks.event = eventDays.contains(day)
        if let range, range.contains(day) {
            marks.inRange = true
            marks.rangeStart = day == range.lowerBound
            marks.rangeEnd = day == range.upperBound
        }
        return marks
    }

    /// Today's week is banded, unless a range is set: the two would
    /// read as one.
    public func isCurrentWeek(_ row: CalDay) -> Bool {
        range == nil && (0..<7).contains(today.ordinal - row.ordinal)
    }

    /// The first days of the weeks of the month shown, whatever a slide
    /// still holds beside them.
    public var monthRows: [CalDay] { window }

    // MARK: Month & focus

    /// Shows `day`'s month. The focused day is carried into it when it
    /// isn't already there (same day of the month, clamped).
    private mutating func showMonth(_ day: CalDay) {
        let first = day.startOfMonth
        let changed = first != month
        month = first
        if !focusedDay.sameMonth(as: first) {
            let length = CalDay.daysInMonth(year: first.year, month: first.month)
            focusedDay = CalDay(year: first.year, month: first.month, day: min(focusedDay.day, length))
        }
        previewReturn = nil
        settleFocus()
        layout(animate: true)
        if changed { monthSerial += 1 }
    }

    private mutating func moveFocus(_ day: CalDay) {
        focusedDay = day
        showMonth(day)
    }

    /// Brings the month of a day the host pointed at into view.
    private mutating func reveal(_ day: CalDay) {
        previewReturn = nil // the host has pointed somewhere for good
        if !day.sameMonth(as: month) { showMonth(day) }
    }

    /// The focused day shouldn't be a disabled one: moves it to the
    /// nearest enabled day of the month, if the month has any.
    private mutating func settleFocus() {
        guard disabled(focusedDay) else { return }
        let from = focusedDay.day
        var best: CalDay?
        for d in 1...CalDay.daysInMonth(year: month.year, month: month.month) {
            let day = CalDay(year: month.year, month: month.month, day: d)
            if disabled(day) { continue }
            if best.map({ abs(d - from) < abs($0.day - from) }) ?? true { best = day }
        }
        if let best { focusedDay = best }
    }

    // MARK: Sliding

    /// Puts the month's weeks in the viewport. With `animate`, plans a
    /// slide from wherever the strip is now (mid-slide included),
    /// holding the weeks it passes until it lands; nothing happens if
    /// it is already on them or heading there.
    private mutating func layout(animate: Bool) {
        let target = Self.monthWeeks(month, weekStart: weekStart, fixedWeeks: fixedWeeks)
        if animate, target == window { return }
        window = target
        let from = slide == nil ? 0 : offset
        slide = nil
        let plan = animate && canSlide && !rows.isEmpty ? planSlide(target, offset: from) : nil
        viewRows = target.count
        guard let plan else { return settle() }
        rows = plan.weeks
        contiguous = plan.contiguous
        slide = Slide(from: plan.from, to: plan.to)
        offset = plan.from
        slideSerial += 1
    }

    private struct Plan {
        var weeks: [CalDay]
        var contiguous: Bool
        var from: Double
        var to: Double
    }

    /// The rows to hold and the distance to travel to bring `target`
    /// to the top, from `offset` points into the current rows. Nil:
    /// don't slide.
    private func planSlide(_ target: [CalDay], offset: Double) -> Plan? {
        let h = Self.rowHeight
        let last = rows.count - 1
        // Turning back mid-slide to a month whose rows are all still
        // held: slide back over them.
        if let held = rows.firstIndex(of: target[0]),
           target.indices.allSatisfy({ held + $0 <= last && rows[held + $0] == target[$0] }) {
            return Plan(weeks: rows, contiguous: contiguous, from: offset, to: Double(held) * h)
        }
        // What is on screen now.
        let firstVisible = min(max(Int((offset / h).rounded(.down)), 0), last)
        let lastVisible = min(max(Int((offset / h).rounded(.up)) + viewRows - 1, firstVisible), last)
        let into = offset - Double(firstVisible) * h
        let top = rows[firstVisible]
        let bottom = rows[lastVisible]
        let first = target[0]
        let end = target[target.count - 1]
        let distance = Self.weeksBetween(top, first)
        if contiguous, abs(distance) <= Self.maxSlideWeeks {
            // Every week from the earliest on screen or wanted to the latest.
            let start = distance < 0 ? first : top
            let stop = max(end, bottom)
            let weeks = (0...Self.weeksBetween(start, stop)).map { start.shifted(days: 7 * $0) }
            return Plan(
                weeks: weeks, contiguous: true,
                from: Double(Self.weeksBetween(start, top)) * h + into,
                to: Double(Self.weeksBetween(start, first)) * h)
        }
        // Too far: what is on screen, with the month straight after
        // (or before) it. A week can't be in the strip twice.
        let visible = Array(rows[firstVisible...lastVisible])
        if visible.contains(where: target.contains) { return nil }
        return distance > 0
            ? Plan(weeks: visible + target, contiguous: false, from: into, to: Double(visible.count) * h)
            : Plan(weeks: target + visible, contiguous: false, from: Double(target.count) * h + into, to: 0)
    }

    // MARK: Dates

    /// Days from the start of `day`'s week back to it.
    public static func daysIntoWeek(_ day: CalDay, weekStart: Int) -> Int {
        (day.weekday - weekStart + 7) % 7
    }

    /// The first days of the weeks of `month`, the first and last weeks
    /// filled from the months either side. Always six under
    /// `fixedWeeks`, the extra filled from the next month.
    public static func monthWeeks(_ month: CalDay, weekStart: Int, fixedWeeks: Bool) -> [CalDay] {
        let first = month.startOfMonth
        let before = daysIntoWeek(first, weekStart: weekStart)
        let length = CalDay.daysInMonth(year: first.year, month: first.month)
        let count = fixedWeeks ? 6 : (length + before + 6) / 7
        return (0..<count).map { first.shifted(days: 7 * $0 - before) }
    }

    /// Whole weeks from `a` to `b`, negative when `b` is earlier.
    public static func weeksBetween(_ a: CalDay, _ b: CalDay) -> Int {
        Int((Double(b.ordinal - a.ordinal) / 7).rounded())
    }

    /// Where a move from `from` to `target` should land when days can
    /// be disabled: `target` if it is enabled; else, with `onward`, the
    /// first enabled day past it in the direction of travel (within a
    /// year); else the enabled day nearest `target` on the way back to
    /// `from`. Nil when there is none: don't move.
    public static func nearestEnabledDay(
        from: CalDay, target: CalDay, onward: Bool = true, isDisabled: (CalDay) -> Bool
    ) -> CalDay? {
        if !isDisabled(target) { return target }
        let dir = target < from ? -1 : 1
        if onward {
            for i in 1...366 {
                let day = target.shifted(days: dir * i)
                if !isDisabled(day) { return day }
            }
        }
        var day = target.shifted(days: -dir)
        while dir * (day.ordinal - from.ordinal) > 0 {
            if !isDisabled(day) { return day }
            day = day.shifted(days: -dir)
        }
        return nil
    }

    // MARK: Easing

    /// The slide's curve, CSS's `cubic-bezier(0.2, 0.8, 0.2, 1)`: how
    /// far along (0 to 1) the strip is at `t` (0 to 1) of its time.
    public static func slideEase(_ t: Double) -> Double {
        cubicBezier(x1: 0.2, y1: 0.8, x2: 0.2, y2: 1, at: t)
    }

    static func cubicBezier(x1: Double, y1: Double, x2: Double, y2: Double, at x: Double) -> Double {
        guard x > 0 else { return 0 }
        guard x < 1 else { return 1 }
        func curve(_ a: Double, _ b: Double, _ s: Double) -> Double {
            let r = 1 - s
            return 3 * r * r * s * a + 3 * r * s * s * b + s * s * s
        }
        // x is monotonic in the parameter: bisect for it.
        var lo = 0.0
        var hi = 1.0
        for _ in 0..<40 {
            let mid = (lo + hi) / 2
            if curve(x1, x2, mid) < x { lo = mid } else { hi = mid }
        }
        return curve(y1, y2, (lo + hi) / 2)
    }
}
