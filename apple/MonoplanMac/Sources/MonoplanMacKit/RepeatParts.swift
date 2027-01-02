// A repeat rule taken apart, for the custom repeat editor and the rule's
// words (spec/events-plan.md "Custom rules"): the core's `Repeat`
// (`core/src/repeat.rs`), as the web's `readRepeat`, `writeRepeat` and
// `draftRule` (`js/web/src/repeat.ts`). The days a rule falls on are the
// engine's to work out (`crates/api/src/repeat.rs`), never done here.

import Foundation

public struct RepeatParts: Equatable, Sendable {
    public static let maxInterval = 99
    public static let maxCount = 999

    public enum Unit: String, CaseIterable, Sendable {
        case day = "DAILY", week = "WEEKLY", month = "MONTHLY", year = "YEARLY"
    }

    /// The first to fourth, or the last (-1), of a weekday in a month.
    /// Weekdays count from Monday (0) throughout.
    public struct NthWeekday: Hashable, Sendable {
        public let nth: Int
        public let weekday: Int

        public init(nth: Int, weekday: Int) {
            self.nth = nth
            self.weekday = weekday
        }
    }

    /// When a repeat ends: one or the other, or never.
    public enum End: Equatable, Sendable {
        case never
        /// The last day an occurrence may start on.
        case until(CalDay)
        /// After this many occurrences, counted from the first.
        case count(Int)
    }

    public var unit: Unit
    /// Every this many units, counted from the `when`'s own.
    public var interval: Int
    /// Weekly: the days it falls on; nil is the start's own.
    public var days: Set<Int>?
    /// Monthly and yearly: a weekday of the month; nil is the start's
    /// date.
    public var on: NthWeekday?
    /// The month (1 to 12) of a yearly `on`.
    public var month: Int?
    public var end: End

    public init(
        unit: Unit, interval: Int = 1, days: Set<Int>? = nil, on: NthWeekday? = nil, month: Int? = nil,
        end: End = .never
    ) {
        self.unit = unit
        self.interval = interval
        self.days = days
        self.on = on
        self.month = month
        self.end = end
    }

    private static let codes = ["MO", "TU", "WE", "TH", "FR", "SA", "SU"]

    /// The one spelling of the rule, as stored.
    public var rule: String {
        var out = "FREQ=\(unit.rawValue)"
        if interval != 1 { out += ";INTERVAL=\(interval)" }
        if let month { out += ";BYMONTH=\(month)" }
        if let days { out += ";BYDAY=" + days.sorted().map { Self.codes[$0] }.joined(separator: ",") }
        if let on { out += ";BYDAY=\(on.nth)\(Self.codes[on.weekday])" }
        switch end {
        case .never: break
        case .until(let day): out += ";UNTIL=" + day.stamp.replacingOccurrences(of: "-", with: "")
        case .count(let count): out += ";COUNT=\(count)"
        }
        return out
    }

    /// The rule taken apart; nil for one this build does not know,
    /// another spelling of a known one included.
    public init?(rule: String) {
        var fields: [String: String] = [:]
        for part in rule.split(separator: ";", omittingEmptySubsequences: false) {
            let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { return nil }
            fields[pair[0]] = pair[1]
        }
        guard let unit = fields["FREQ"].flatMap(Unit.init(rawValue:)) else { return nil }
        self.init(unit: unit)
        if let text = fields["INTERVAL"] {
            guard let value = Int(text), (1...Self.maxInterval).contains(value) else { return nil }
            interval = value
        }
        if let text = fields["BYMONTH"] {
            guard let value = Int(text), (1...12).contains(value) else { return nil }
            month = value
        }
        if let text = fields["BYDAY"] {
            switch unit {
            case .day: return nil
            case .week:
                let named = text.split(separator: ",").map { Self.codes.firstIndex(of: String($0)) }
                guard !named.isEmpty, !named.contains(nil) else { return nil }
                days = Set(named.compactMap { $0 })
            case .month, .year:
                guard let weekday = Self.codes.firstIndex(of: String(text.suffix(2))),
                      let nth = Int(text.dropLast(2)), nth == -1 || (1...4).contains(nth)
                else { return nil }
                on = NthWeekday(nth: nth, weekday: weekday)
            }
        }
        // A weekday of the year's month needs the month, and nothing
        // else does.
        guard (month != nil) == (unit == .year && on != nil) else { return nil }
        if let text = fields["UNTIL"] {
            guard text.count == 8,
                  let day = CalDay(stamp: "\(text.prefix(4))-\(text.dropFirst(4).prefix(2))-\(text.suffix(2))")
            else { return nil }
            end = .until(day)
        }
        if let text = fields["COUNT"] {
            guard let value = Int(text), (1...Self.maxCount).contains(value) else { return nil }
            end = .count(value)
        }
        // One spelling per rule: order, doubled and unknown parts.
        guard self.rule == rule else { return nil }
    }

    /// The rule names its weekdays rather than reading its day off the
    /// `when`, so moving an occurrence to another day does not move it.
    public var namesWeekdays: Bool { days != nil || on != nil }

    /// What an edited draft stores for an event on `day`: parts that do
    /// not belong to its unit are left out, and so is a lone weekday that
    /// is the event's own, so that the rule follows the event when its
    /// date moves.
    public func stored(for day: CalDay) -> RepeatParts {
        var out = RepeatParts(unit: unit, interval: interval, end: end)
        switch unit {
        case .day: break
        case .week:
            if let days, !days.isEmpty, days != [Self.weekday(of: day)] { out.days = days }
        case .month: out.on = on
        case .year:
            out.on = on
            if on != nil { out.month = month ?? day.month }
        }
        return out
    }

    /// From Monday (0).
    public static func weekday(of day: CalDay) -> Int { (day.weekday + 6) % 7 }

    /// The weekdays of its month `day` can be named by: the first to
    /// fourth of its weekday, and the last.
    public static func monthWeekdays(of day: CalDay) -> [NthWeekday] {
        let nth = (day.day + 6) / 7
        let last = day.day + 7 > CalDay.daysInMonth(year: day.year, month: day.month)
        return ((nth <= 4 ? [nth] : []) + (last ? [-1] : [])).map {
            NthWeekday(nth: $0, weekday: weekday(of: day))
        }
    }
}
